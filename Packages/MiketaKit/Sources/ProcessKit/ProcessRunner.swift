import Darwin
import Foundation
import os
import Subprocess
import System

/// swift-subprocess による `ProcessRunning` の実装（設計書 4.1）。
///
/// 子プロセスは `createSession = true` で起動し、端末から切り離して自分のプロセスグループの長にする。
/// タイムアウト、Task のキャンセル、標準出力の上限で止めるときは、プロセスグループへ TERM を送り、
/// 猶予のうちにグループのすべてのプロセスが終わらなければ KILL を送る。
public struct ProcessRunner: ProcessRunning {
    /// 短命な実行の既定のタイムアウト（設計書 4.1）
    public static let defaultTimeout: Duration = .seconds(60)

    /// TERM を送ってから KILL を送るまでの猶予
    public let terminationGracePeriod: Duration

    public init(terminationGracePeriod: Duration = .seconds(2)) {
        self.terminationGracePeriod = terminationGracePeriod
    }

    public func run(_ spec: CommandSpec, limits: OutputLimits, timeout: Duration?) async throws -> CommandResult {
        try await Self.execute(spec, limits: limits, timeout: timeout, gracePeriod: terminationGracePeriod)
    }

    public func run(
        _ spec: CommandSpec,
        limits: OutputLimits,
        timeout: Duration?,
        onStandardErrorLine: @escaping @Sendable (Data) -> Void
    ) async throws -> CommandResult {
        try await Self.execute(
            spec,
            limits: limits,
            timeout: timeout,
            gracePeriod: terminationGracePeriod,
            onStandardErrorLine: onStandardErrorLine
        )
    }

    /// 標準の 3 つのほかに記述子を子プロセスへ渡して実行する（シェル環境の取得の結果を受ける記述子。設計書 4.2）。
    ///
    /// - Parameter descriptors: 子プロセスでの番号（3 以上）から、親の記述子への対応。親の記述子は
    ///   実行が終わるまで呼び出し側が開いておく
    func run(
        _ spec: CommandSpec,
        limits: OutputLimits,
        timeout: Duration?,
        passing descriptors: [CInt: FileDescriptor]
    ) async throws -> CommandResult {
        try await Self.execute(
            spec,
            limits: limits,
            timeout: timeout,
            gracePeriod: terminationGracePeriod,
            passing: descriptors
        )
    }

    /// 標準出力と標準エラーを `/dev/null` に向けて実行し、終わり方だけを返す（シェル環境の取得。設計書 4.2）。
    ///
    /// 出力をパイプにしないので、子プロセスが起動した常駐プロセスが出力を引き継いでも、子プロセスが終わった後に
    /// 書いて SIGPIPE で終わることはない。子プロセス（グループの長）が終わったら戻り、残った子孫には触れない。
    /// タイムアウトとキャンセルでは、`run` と同じくプロセスグループを終了する。
    func runDiscardingOutput(
        _ spec: CommandSpec,
        timeout: Duration?,
        passing descriptors: [CInt: FileDescriptor] = [:]
    ) async throws -> TerminationStatus {
        try await Self.executeDiscardingOutput(
            spec,
            timeout: timeout,
            gracePeriod: terminationGracePeriod,
            passing: descriptors
        )
    }
}

// MARK: - 実行

extension ProcessRunner {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit",
        category: "ProcessKit.exec"
    )

    /// 実行の本体。メインアクターから呼ばれてもメインスレッドを塞がないよう、`@concurrent` にする（設計書 3.1）
    @concurrent
    private static func execute(
        _ spec: CommandSpec,
        limits: OutputLimits,
        timeout: Duration?,
        gracePeriod: Duration,
        passing descriptors: [CInt: FileDescriptor] = [:],
        onStandardErrorLine: (@Sendable (Data) -> Void)? = nil
    ) async throws -> CommandResult {
        try Task.checkCancellation()

        let standardInput = try StandardInputSource.open(spec.standardInput)
        defer { try? standardInput.close() }
        let configuration = makeConfiguration(spec, gracePeriod: gracePeriod, passing: descriptors)

        let start = ContinuousClock.now
        let execution: ExecutionResult<Outcome, SequenceOutput, SequenceOutput>
        do {
            execution = try await Subprocess.run(
                configuration,
                input: .fileDescriptor(standardInput, closeAfterSpawningProcess: false),
                output: .sequence,
                error: .sequence
            ) { execution in
                let pid = execution.processIdentifier.value
                logger.debug(
                    "Started process \(pid, privacy: .public): \(spec.executable.path(percentEncoded: false), privacy: .private) with \(spec.arguments.count, privacy: .public) arguments"
                )
                return await supervise(
                    execution,
                    limits: limits,
                    timeout: timeout,
                    gracePeriod: gracePeriod,
                    onStandardErrorLine: onStandardErrorLine
                )
            }
        } catch {
            throw launchError(error, spec: spec)
        }

        let elapsed = ContinuousClock.now - start
        let pid = execution.processIdentifier.value
        switch execution.closureResult {
        case .completed(let standardOutput, let standardError):
            let status = TerminationStatus(execution.terminationStatus)
            logger.debug(
                "Process \(pid, privacy: .public) finished with \(String(describing: status), privacy: .public) in \(elapsed, privacy: .public)"
            )
            return CommandResult(
                status: status,
                standardOutput: Data(standardOutput),
                standardError: Data(standardError.bytes),
                isStandardErrorTruncated: standardError.isTruncated
            )
        case .cancelled:
            logger.info("Process \(pid, privacy: .public) was terminated by cancellation after \(elapsed, privacy: .public)")
            throw CancellationError()
        case .timedOut:
            logger.error("Process \(pid, privacy: .public) timed out after \(elapsed, privacy: .public)")
            throw ProcessError.timedOut(timeout ?? elapsed)
        case .outputLimitExceeded:
            logger.error(
                "Process \(pid, privacy: .public) exceeded the output limit of \(limits.standardOutput, privacy: .public) bytes"
            )
            throw ProcessError.outputLimitExceeded(limit: limits.standardOutput)
        case .readFailed(let code):
            logger.error("Failed to read output of process \(pid, privacy: .public): errno \(code ?? 0, privacy: .public)")
            throw ProcessError.ioFailed(errno: code)
        }
    }

    /// 出力を `/dev/null` に向けた実行の本体
    @concurrent
    private static func executeDiscardingOutput(
        _ spec: CommandSpec,
        timeout: Duration?,
        gracePeriod: Duration,
        passing descriptors: [CInt: FileDescriptor]
    ) async throws -> TerminationStatus {
        try Task.checkCancellation()

        let standardInput = try StandardInputSource.open(spec.standardInput)
        defer { try? standardInput.close() }
        let configuration = makeConfiguration(spec, gracePeriod: gracePeriod, passing: descriptors)

        let start = ContinuousClock.now
        let execution: ExecutionResult<Outcome, DiscardedOutput, DiscardedOutput>
        do {
            execution = try await Subprocess.run(
                configuration,
                input: .fileDescriptor(standardInput, closeAfterSpawningProcess: false),
                output: .discarded,
                error: .discarded
            ) { execution in
                let pid = execution.processIdentifier.value
                logger.debug(
                    "Started process \(pid, privacy: .public) without output: \(spec.executable.path(percentEncoded: false), privacy: .private) with \(spec.arguments.count, privacy: .public) arguments"
                )
                return await superviseExit(of: pid, timeout: timeout, gracePeriod: gracePeriod)
            }
        } catch {
            throw launchError(error, spec: spec)
        }

        let elapsed = ContinuousClock.now - start
        let pid = execution.processIdentifier.value
        switch execution.closureResult {
        case .cancelled:
            logger.info("Process \(pid, privacy: .public) was terminated by cancellation after \(elapsed, privacy: .public)")
            throw CancellationError()
        case .timedOut:
            logger.error("Process \(pid, privacy: .public) timed out after \(elapsed, privacy: .public)")
            throw ProcessError.timedOut(timeout ?? elapsed)
        case .completed, .outputLimitExceeded, .readFailed:
            let status = TerminationStatus(execution.terminationStatus)
            logger.debug(
                "Process \(pid, privacy: .public) finished with \(String(describing: status), privacy: .public) in \(elapsed, privacy: .public)"
            )
            return status
        }
    }

    /// 子プロセス（グループの長）の終了を待つ。タイムアウトかキャンセルなら、プロセスグループを終了する。
    /// 長が先に終わったときは、残った子孫に触れない
    private static func superviseExit(of pid: pid_t, timeout: Duration?, gracePeriod: Duration) async -> Outcome {
        await withTaskGroup(of: Event.self) { group in
            group.addTask {
                await ProcessGroup.waitForExit(pid) ? .exited : .cancelled
            }
            if let timeout {
                group.addTask {
                    do {
                        try await Task.sleep(for: timeout)
                        return .timedOut
                    } catch {
                        return .cancelled
                    }
                }
            }
            var stopReason: Outcome?
            if let event = await group.next() {
                switch event {
                case .exited: stopReason = nil
                case .timedOut: stopReason = .timedOut
                default: stopReason = .cancelled
                }
            }
            if Task.isCancelled {
                stopReason = .cancelled
            }
            if let stopReason {
                // Task のキャンセルでは、swift-subprocess の teardownSequence が TERM を送る
                let isCancellation = if case .cancelled = stopReason { true } else { false }
                await ProcessGroup.terminate(pid, sendTerminate: !isCancellation, gracePeriod: gracePeriod)
                group.cancelAll()
                return stopReason
            }
            group.cancelAll()
            return .completed(standardOutput: [], standardError: TailBuffer(limit: 0))
        }
    }

    /// swift-subprocess の構成。`createSession` で端末から切り離し、終了の手順をプロセスグループへ向ける（設計書 4.1）
    private static func makeConfiguration(
        _ spec: CommandSpec,
        gracePeriod: Duration,
        passing descriptors: [CInt: FileDescriptor]
    ) -> Configuration {
        var platformOptions = PlatformOptions()
        platformOptions.createSession = true
        platformOptions.teardownSequence = [
            .gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: gracePeriod),
        ]
        if !descriptors.isEmpty {
            platformOptions.preSpawnProcessConfigurator = descriptorPassingConfigurator(descriptors)
        }
        return Configuration(
            executable: .path(FilePath(spec.executable.path(percentEncoded: false))),
            arguments: Arguments(spec.arguments),
            environment: spec.environment.subprocessEnvironment,
            workingDirectory: FilePath(spec.workingDirectory.path(percentEncoded: false)),
            platformOptions: platformOptions
        )
    }

    /// 起動と監視の失敗を、投げるエラー（`ProcessError` か `CancellationError`）に写す
    private static func launchError(_ error: any Error, spec: CommandSpec) -> any Error {
        if error is CancellationError || Task.isCancelled {
            return CancellationError()
        }
        if let error = error as? SubprocessError {
            let processError = ProcessError(launching: spec, error)
            logger.error("Failed to run process: \(String(describing: processError), privacy: .private)")
            return processError
        }
        // 本体は投げないので、swift-subprocess が SubprocessError 以外を投げたときだけ来る
        logger.error("Failed to run process: \(String(describing: error), privacy: .private)")
        return ProcessError.ioFailed(errno: (error as? Errno)?.rawValue)
    }

    /// 記述子を子プロセスへ渡す file action を足す（設計書 4.2 の「記述子の渡し方」）。
    ///
    /// swift-subprocess は `POSIX_SPAWN_CLOEXEC_DEFAULT` で起動するので、file action で指定した記述子だけが
    /// 子プロセスに渡る。元と先の番号が同じとき、`adddup2` では close-on-exec が外れずに渡らない（実機）ので、
    /// `addinherit_np` を使う。swift-subprocess は標準の 3 つの dup2 を先に足しているので、ここで 3 以上の
    /// 番号を上書きしても、標準の 3 つには影響しない。
    private static func descriptorPassingConfigurator(
        _ descriptors: [CInt: FileDescriptor]
    ) -> @Sendable (inout posix_spawnattr_t?, inout posix_spawn_file_actions_t?) throws -> Void {
        let pairs = descriptors.map { (target: $0.key, source: $0.value.rawValue) }
        return { _, fileActions in
            for pair in pairs {
                precondition(pair.target > STDERR_FILENO, "Standard descriptors are set by swift-subprocess")
                let result = if pair.source == pair.target {
                    posix_spawn_file_actions_addinherit_np(&fileActions, pair.source)
                } else {
                    posix_spawn_file_actions_adddup2(&fileActions, pair.source, pair.target)
                }
                guard result == 0 else { throw Errno(rawValue: result) }
            }
        }
    }

    /// 実行の本体の結果
    private enum Outcome: Sendable {
        case completed(standardOutput: [UInt8], standardError: TailBuffer)
        case cancelled
        case timedOut
        case outputLimitExceeded
        case readFailed(errno: Int32?)
    }

    /// 本体の中の各 Task から届く出来事
    private enum Event: Sendable {
        case standardOutput([UInt8])
        case standardOutputExceeded
        case standardError(TailBuffer)
        case readFailed(errno: Int32?)
        case exited
        case timedOut
        case cancelled
    }

    /// 出力を読み、子プロセスの終了、タイムアウト、キャンセルを見張る。
    ///
    /// 子プロセスが終わるまで戻らない。swift-subprocess は本体が戻った後に子プロセスを回収するので、
    /// 本体の中ではグループ ID が再利用されず、孫プロセスへ安全にシグナルを送れる。
    private static func supervise(
        _ execution: Execution<FileDescriptorInput, SequenceOutput, SequenceOutput>,
        limits: OutputLimits,
        timeout: Duration?,
        gracePeriod: Duration,
        onStandardErrorLine: (@Sendable (Data) -> Void)?
    ) async -> Outcome {
        let pid = execution.processIdentifier.value
        return await withTaskGroup(of: Event.self) { group in
            group.addTask {
                await readHead(of: execution.standardOutput, limit: limits.standardOutput)
            }
            group.addTask {
                await readTail(of: execution.standardError, limit: limits.standardError, onLine: onStandardErrorLine)
            }
            if let timeout {
                group.addTask {
                    do {
                        try await Task.sleep(for: timeout)
                        return .timedOut
                    } catch {
                        return .cancelled
                    }
                }
            }

            var standardOutput: [UInt8]?
            var standardError: TailBuffer?
            var isWaitingForExit = false
            var stopReason: Outcome?
            eventLoop: while let event = await group.next() {
                switch event {
                case .standardOutput(let bytes):
                    standardOutput = bytes
                case .standardError(let tail):
                    standardError = tail
                case .standardOutputExceeded:
                    stopReason = .outputLimitExceeded
                case .readFailed(let code):
                    stopReason = .readFailed(errno: code)
                case .timedOut:
                    stopReason = .timedOut
                case .cancelled:
                    stopReason = .cancelled
                case .exited:
                    break eventLoop
                }
                // 出力の読み取りは、Task のキャンセルでも途中で終わる。キャンセルを先に確かめる
                if Task.isCancelled {
                    stopReason = .cancelled
                }
                if stopReason != nil {
                    break eventLoop
                }
                // 出力が閉じても、子プロセスが終わったとは限らない。終了を待つ間もタイムアウトを効かせる
                if standardOutput != nil, standardError != nil, !isWaitingForExit {
                    isWaitingForExit = true
                    group.addTask {
                        await ProcessGroup.waitForExit(pid) ? .exited : .cancelled
                    }
                }
            }

            if let stopReason {
                // Task のキャンセルでは、swift-subprocess の teardownSequence が TERM を送る
                let isCancellation = if case .cancelled = stopReason { true } else { false }
                await ProcessGroup.terminate(pid, sendTerminate: !isCancellation, gracePeriod: gracePeriod)
                // グループが終わったので、出力の読み取りは終わる。残りの Task（タイムアウトなど）を止めて待つ
                group.cancelAll()
                return stopReason
            }
            group.cancelAll()
            return .completed(standardOutput: standardOutput ?? [], standardError: standardError ?? TailBuffer(limit: 0))
        }
    }

    /// 標準出力を読む。上限を超えたら読むのをやめる
    private static func readHead(of sequence: SubprocessOutputSequence, limit: Int) async -> Event {
        var bytes: [UInt8] = []
        do {
            for try await buffer in sequence {
                guard bytes.count + buffer.count <= limit else {
                    return .standardOutputExceeded
                }
                buffer.withUnsafeBytes { bytes.append(contentsOf: $0) }
            }
            return .standardOutput(bytes)
        } catch {
            return .readFailed(errno: (error as? SubprocessError)?.underlyingError?.rawValue)
        }
    }

    /// 標準エラーを終わりまで読み、末尾だけを残す。`onLine` があれば、行に分けて渡す（設計書 4.1）
    private static func readTail(
        of sequence: SubprocessOutputSequence,
        limit: Int,
        onLine: (@Sendable (Data) -> Void)?
    ) async -> Event {
        var tail = TailBuffer(limit: limit)
        var splitter = LineSplitter()
        do {
            for try await buffer in sequence {
                buffer.withUnsafeBytes { bytes in
                    tail.append(bytes)
                    if let onLine {
                        splitter.append(bytes, emit: onLine)
                    }
                }
            }
            tail.finish()
            if let onLine {
                splitter.finish(emit: onLine)
            }
            return .standardError(tail)
        } catch {
            return .readFailed(errno: (error as? SubprocessError)?.underlyingError?.rawValue)
        }
    }
}

// MARK: - 標準エラーの末尾

/// 末尾の `limit` バイトだけを残すバッファ。先頭を捨てる処理は、ある程度たまってからまとめて行う
struct TailBuffer: Sendable {
    let limit: Int
    private(set) var bytes: [UInt8] = []
    private(set) var isTruncated = false

    init(limit: Int) {
        self.limit = limit
    }

    mutating func append(_ chunk: UnsafeRawBufferPointer) {
        guard !chunk.isEmpty else { return }
        bytes.append(contentsOf: chunk)
        // 毎回先頭を詰めると、上限が大きいときに複写が多くなる。上限の 4 分の 1（最低 64 KiB）を超えてから詰める
        if bytes.count > limit + max(limit / 4, 64 * 1024) {
            trim()
        }
    }

    /// 上限を超えた分を先頭から捨てる
    mutating func finish() {
        if bytes.count > limit {
            trim()
        }
    }

    private mutating func trim() {
        bytes.removeFirst(bytes.count - limit)
        isTruncated = true
    }
}

// MARK: - swift-subprocess との変換

extension ProcessEnvironment {
    /// swift-subprocess の環境。`.custom` なので、アプリの環境は継承しない
    var subprocessEnvironment: Subprocess.Environment {
        var values: [Subprocess.Environment.Key: String] = [:]
        for (name, value) in variables {
            if let key = Subprocess.Environment.Key(rawValue: name) {
                values[key] = value
            }
        }
        return .custom(values)
    }
}

extension TerminationStatus {
    init(_ status: Subprocess.TerminationStatus) {
        switch status {
        case .exited(let code): self = .exited(code)
        case .signaled(let signal): self = .signaled(signal)
        }
    }
}

extension ProcessError {
    /// 起動や監視の失敗を写す
    init(launching spec: CommandSpec, _ error: SubprocessError) {
        let code = error.underlyingError?.rawValue
        switch error.code {
        case .executableNotFound:
            // swift-subprocess は、実行ファイルがないときも実行できないときも executableNotFound を返す
            self = Self.classifyExecutable(spec.executable)
        case .failedToChangeWorkingDirectory:
            self = .workingDirectoryUnavailable(spec.workingDirectory)
        case .spawnFailed:
            if code == ENOEXEC || code == EACCES || code == ENOENT {
                self = Self.classifyExecutable(spec.executable)
            } else {
                self = .launchFailed(errno: code)
            }
        case .failedToReadFromSubprocess, .failedToWriteToSubprocess, .asyncIOFailed, .failedToMonitorProcess,
             .outputLimitExceeded, .processControlFailed:
            self = .ioFailed(errno: code)
        default:
            self = .launchFailed(errno: code)
        }
    }

    /// 実行ファイルがなければ `executableNotFound`、あれば `executableNotRunnable`。
    /// ある実行ファイルを起動できないのは、実行権限がない、ディレクトリである、インタプリタがないなどのとき
    private static func classifyExecutable(_ executable: URL) -> ProcessError {
        if FileManager.default.fileExists(atPath: executable.path(percentEncoded: false)) {
            .executableNotRunnable(executable)
        } else {
            .executableNotFound(executable)
        }
    }
}
