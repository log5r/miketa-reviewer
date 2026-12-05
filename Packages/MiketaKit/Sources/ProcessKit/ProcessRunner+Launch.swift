import Darwin
import Dispatch
import Foundation
import os
import Subprocess
import Synchronization
import System

// MARK: - 長命な実行

extension ProcessRunner {
    public func launch(_ spec: CommandSpec, limits: LaunchLimits) async throws -> any LongRunningProcess {
        try await Self.launchProcess(spec, limits: limits, gracePeriod: terminationGracePeriod)
    }

    /// 長命な実行の起動。子プロセスが起動したら戻り、監視は切り離した Task で続ける（設計書 4.1）
    @concurrent
    private static func launchProcess(
        _ spec: CommandSpec,
        limits: LaunchLimits,
        gracePeriod: Duration
    ) async throws -> RunningProcess {
        try Task.checkCancellation()

        let pipe = try makeStandardInputPipe()
        let process = RunningProcess(standardInput: pipe.writeEnd, limits: limits, gracePeriod: gracePeriod)
        let configuration = makeConfiguration(spec, gracePeriod: gracePeriod, passing: [:])
        let startup = Startup()

        // 呼び出した Task が終わっても子プロセスは動き続けるので、監視は切り離した Task で行う
        Task.detached {
            let status: TerminationStatus
            do {
                let execution = try await Subprocess.run(
                    configuration,
                    input: .fileDescriptor(pipe.readEnd, closeAfterSpawningProcess: false),
                    output: .sequence,
                    error: .sequence
                ) { execution in
                    let pid = execution.processIdentifier.value
                    // 子プロセスは読み取り側を引き継いだので、こちらの分を閉じる。子プロセスが標準入力を閉じたり
                    // 終わったりしたら、書き込みが EPIPE で失敗するようになる
                    try? pipe.readEnd.close()
                    logger.debug(
                        "Launched process \(pid, privacy: .public): \(spec.executable.path(percentEncoded: false), privacy: .private) with \(spec.arguments.count, privacy: .public) arguments"
                    )
                    process.processIdentifier = pid
                    startup.succeed(pid)
                    await process.supervise(execution)
                }
                status = TerminationStatus(execution.terminationStatus)
            } catch {
                if startup.fail(launchError(error, spec: spec)) {
                    // 起動の前に失敗した。子プロセスはないので、両端を閉じて終える
                    try? pipe.readEnd.close()
                    process.abandon()
                    return
                }
                // 起動の後の監視の失敗。終了の状態は分からない
                logger.error("Failed to supervise process: \(String(describing: error), privacy: .private)")
                status = .exited(-1)
            }
            await process.finish(status: status)
        }

        _ = try await startup.wait()
        return process
    }

    /// 標準入力のパイプを作る。書き込み側に `F_SETNOSIGPIPE` を付け、子プロセスが読み取り側を閉じた後の書き込みを
    /// SIGPIPE（アプリの終了）でなく EPIPE のエラーにする（設計書 4.1）
    private static func makeStandardInputPipe() throws -> (readEnd: FileDescriptor, writeEnd: FileDescriptor) {
        let pipe: (readEnd: FileDescriptor, writeEnd: FileDescriptor)
        do {
            pipe = try FileDescriptor.pipe()
        } catch {
            throw ProcessError.ioFailed(errno: (error as? Errno)?.rawValue)
        }
        // ほかの子プロセスに書き込み側が渡ると、子プロセスの標準入力が閉じなくなるので close-on-exec を付ける
        guard fcntl(pipe.writeEnd.rawValue, F_SETNOSIGPIPE, 1) == 0,
              fcntl(pipe.writeEnd.rawValue, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(pipe.readEnd.rawValue, F_SETFD, FD_CLOEXEC) == 0
        else {
            let code = errno
            try? pipe.readEnd.close()
            try? pipe.writeEnd.close()
            throw ProcessError.ioFailed(errno: code)
        }
        return pipe
    }

    /// 起動の成否を、起動を待つ側へ 1 度だけ伝える
    private final class Startup: Sendable {
        private enum State {
            case waiting(CheckedContinuation<pid_t, any Error>?)
            case started(pid_t)
            case failed(any Error)
        }

        private let state = Mutex(State.waiting(nil))

        func wait() async throws -> pid_t {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<pid_t, any Error>? = state.withLock { state in
                    switch state {
                    case .waiting:
                        state = .waiting(continuation)
                        return nil
                    case .started(let pid):
                        return .success(pid)
                    case .failed(let error):
                        return .failure(error)
                    }
                }
                if let result {
                    continuation.resume(with: result)
                }
            }
        }

        func succeed(_ pid: pid_t) {
            let continuation = state.withLock { state -> CheckedContinuation<pid_t, any Error>? in
                guard case .waiting(let continuation) = state else { return nil }
                state = .started(pid)
                return continuation
            }
            continuation?.resume(returning: pid)
        }

        /// 起動の前の失敗なら伝えて true を返す。もう起動していたら false
        func fail(_ error: any Error) -> Bool {
            let outcome = state.withLock { state -> (Bool, CheckedContinuation<pid_t, any Error>?) in
                guard case .waiting(let continuation) = state else { return (false, nil) }
                state = .failed(error)
                return (true, continuation)
            }
            outcome.1?.resume(throwing: error)
            return outcome.0
        }
    }
}

// MARK: - 動いている子プロセス

/// `ProcessRunner.launch` が返す長命な子プロセス（設計書 4.1）
final class RunningProcess: LongRunningProcess {
    let stdoutLines: AsyncThrowingStream<Data, any Error>
    let stderrLines: AsyncThrowingStream<Data, any Error>

    var processIdentifier: Int32 {
        get { state.withLock { $0.processIdentifier } }
        set { state.withLock { $0.processIdentifier = newValue } }
    }

    private let stdoutContinuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let stderrContinuation: AsyncThrowingStream<Data, any Error>.Continuation
    /// `terminate(grace:)` の要求を監視の本体へ渡す。シグナルは本体の中（子プロセスを回収する前）でだけ送る
    private let terminationRequests: AsyncStream<Duration>
    private let terminationRequestContinuation: AsyncStream<Duration>.Continuation
    private let limits: LaunchLimits
    private let gracePeriod: Duration
    private let state: Mutex<State>
    /// 標準入力への書き込みを直列にする。書き込みはブロックするので、協調スレッドプールでなくここで行う
    private let inputQueue = DispatchQueue(label: "ProcessKit.LongRunningProcess.input")
    /// 標準入力の書き込み側。`inputQueue` の上でだけ触る
    private nonisolated(unsafe) var standardInput: FileDescriptor?

    private struct State {
        var processIdentifier: Int32 = 0
        var standardErrorTail: TailBuffer
        var status: TerminationStatus?
        var exitWaiters: [CheckedContinuation<TerminationStatus, Never>] = []
    }

    /// 標準エラーの、読まれない行を残す数
    static let bufferedStandardErrorLines = 1000

    init(standardInput: FileDescriptor, limits: LaunchLimits, gracePeriod: Duration) {
        self.standardInput = standardInput
        self.limits = limits
        self.gracePeriod = gracePeriod
        state = Mutex(State(standardErrorTail: TailBuffer(limit: limits.standardErrorTail)))
        (stdoutLines, stdoutContinuation) = AsyncThrowingStream.makeStream()
        (stderrLines, stderrContinuation) = AsyncThrowingStream.makeStream(
            bufferingPolicy: .bufferingNewest(Self.bufferedStandardErrorLines)
        )
        (terminationRequests, terminationRequestContinuation) = AsyncStream.makeStream()
        // 標準出力を読む Task がキャンセルされたら、プロセスグループを終了する
        stdoutContinuation.onTermination = { [terminationRequestContinuation, gracePeriod] termination in
            if case .cancelled = termination {
                terminationRequestContinuation.yield(gracePeriod)
            }
        }
    }

    // MARK: 標準入力

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            inputQueue.async { [self] in
                guard let standardInput else {
                    continuation.resume(throwing: ProcessError.ioFailed(errno: EPIPE))
                    return
                }
                do {
                    _ = try standardInput.writeAll(data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: ProcessError.ioFailed(errno: (error as? Errno)?.rawValue))
                }
            }
        }
    }

    func closeStandardInput() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            inputQueue.async { [self] in
                closeStandardInputOnQueue()
                continuation.resume()
            }
        }
    }

    private func closeStandardInputOnQueue() {
        try? standardInput?.close()
        standardInput = nil
    }

    // MARK: 終了

    func waitUntilExit() async -> TerminationStatus {
        await withCheckedContinuation { continuation in
            let status = state.withLock { state -> TerminationStatus? in
                if let status = state.status { return status }
                state.exitWaiters.append(continuation)
                return nil
            }
            if let status {
                continuation.resume(returning: status)
            }
        }
    }

    func standardErrorTail() async -> StandardErrorTail {
        state.withLock { state in
            var tail = state.standardErrorTail
            tail.finish()
            return StandardErrorTail(bytes: Data(tail.bytes), isTruncated: tail.isTruncated)
        }
    }

    func terminate(grace: Duration) async -> TerminationStatus {
        // 終わった後の yield は捨てられる
        terminationRequestContinuation.yield(grace)
        return await waitUntilExit()
    }

    /// 監視が終わった。標準入力を閉じ、終了の状態を待つ側へ渡す
    func finish(status: TerminationStatus) async {
        await closeStandardInput()
        terminationRequestContinuation.finish()
        stdoutContinuation.finish()
        stderrContinuation.finish()
        let waiters = state.withLock { state in
            state.status = status
            defer { state.exitWaiters = [] }
            return state.exitWaiters
        }
        for waiter in waiters {
            waiter.resume(returning: status)
        }
    }

    /// 起動の前に失敗したので、この値は呼び出し側に渡らない。持っている資源を閉じる
    func abandon() {
        inputQueue.async { [self] in closeStandardInputOnQueue() }
        terminationRequestContinuation.finish()
        stdoutContinuation.finish()
        stderrContinuation.finish()
    }

    // MARK: 監視の本体

    private enum Event: Sendable {
        case standardOutputClosed
        case standardErrorClosed
        case lineLengthExceeded
        case terminationRequested(Duration)
        case exited
        case none
    }

    /// 出力を読み、終了の要求と子プロセスの終了を見張る。子プロセスが終わるまで戻らない。
    ///
    /// swift-subprocess は本体が戻った後に子プロセスを回収するので、本体の中ではグループ ID が再利用されず、
    /// 孫プロセスへ安全にシグナルを送れる（短命な実行と同じ）。
    func supervise(_ execution: Execution<FileDescriptorInput, SequenceOutput, SequenceOutput>) async {
        let pid = execution.processIdentifier.value
        let requests = terminationRequests
        await withTaskGroup(of: Event.self) { group in
            group.addTask { await self.readStandardOutput(execution.standardOutput) }
            group.addTask { await self.readStandardError(execution.standardError) }
            group.addTask {
                for await grace in requests {
                    return .terminationRequested(grace)
                }
                return .none
            }

            var isStandardOutputClosed = false
            var isStandardErrorClosed = false
            var isWaitingForExit = false
            var stopGrace: Duration?
            eventLoop: while let event = await group.next() {
                switch event {
                case .standardOutputClosed:
                    isStandardOutputClosed = true
                case .standardErrorClosed:
                    isStandardErrorClosed = true
                case .lineLengthExceeded:
                    isStandardOutputClosed = true
                    stopGrace = gracePeriod
                case .terminationRequested(let grace):
                    stopGrace = grace
                case .exited:
                    break eventLoop
                case .none:
                    break
                }
                if stopGrace != nil {
                    break eventLoop
                }
                // 出力が閉じても、子プロセスが終わったとは限らない。終了を待つ間も終了の要求を受ける
                if isStandardOutputClosed, isStandardErrorClosed, !isWaitingForExit {
                    isWaitingForExit = true
                    group.addTask {
                        await ProcessGroup.waitForExit(pid) ? .exited : .none
                    }
                }
            }

            if let stopGrace {
                ProcessRunner.logger.info("Terminating process \(pid, privacy: .public)")
                await ProcessGroup.terminate(pid, sendTerminate: true, gracePeriod: stopGrace)
            }
            // グループが終わったので、出力の読み取りは終わる。終了の要求を待つ Task を止めて待つ
            group.cancelAll()
        }
    }

    /// 標準出力を読み、行に分けて渡す
    private func readStandardOutput(_ sequence: SubprocessOutputSequence) async -> Event {
        var splitter = NewlineSplitter(maximumLineLength: limits.maximumLineLength)
        let continuation = stdoutContinuation
        do {
            for try await buffer in sequence {
                try buffer.withUnsafeBytes { bytes in
                    try splitter.append(bytes) { continuation.yield($0) }
                }
            }
            splitter.finish { continuation.yield($0) }
            continuation.finish()
            return .standardOutputClosed
        } catch is NewlineSplitter.LineLengthExceeded {
            ProcessRunner.logger.error(
                "A line of standard output exceeded \(self.limits.maximumLineLength, privacy: .public) bytes"
            )
            continuation.finish(throwing: ProcessError.lineLengthExceeded(limit: limits.maximumLineLength))
            return .lineLengthExceeded
        } catch {
            let code = (error as? SubprocessError)?.underlyingError?.rawValue
            ProcessRunner.logger.error("Failed to read standard output: errno \(code ?? 0, privacy: .public)")
            continuation.finish(throwing: ProcessError.ioFailed(errno: code))
            return .standardOutputClosed
        }
    }

    /// 標準エラーを終わりまで読み、行に分けて渡し、末尾を残す
    private func readStandardError(_ sequence: SubprocessOutputSequence) async -> Event {
        var splitter = LineSplitter()
        let continuation = stderrContinuation
        do {
            for try await buffer in sequence {
                buffer.withUnsafeBytes { bytes in
                    state.withLock { $0.standardErrorTail.append(bytes) }
                    splitter.append(bytes) { continuation.yield($0) }
                }
            }
            splitter.finish { continuation.yield($0) }
            continuation.finish()
        } catch {
            let code = (error as? SubprocessError)?.underlyingError?.rawValue
            continuation.finish(throwing: ProcessError.ioFailed(errno: code))
        }
        return .standardErrorClosed
    }
}
