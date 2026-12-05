import Darwin
import Foundation
@testable import ProcessKit
import Testing

/// 長命な実行（設計書 4.1。T56）。一時ディレクトリと `/bin/sh` の小さなスクリプトを相手にする。
struct LongRunningProcessTests {
    let runner = ProcessRunner(terminationGracePeriod: .milliseconds(500))

    /// 標準出力の行をすべて集める
    static func collect(_ lines: AsyncThrowingStream<Data, any Error>) async throws -> [String] {
        var result: [String] = []
        for try await line in lines {
            result.append(String(decoding: line, as: UTF8.self))
        }
        return result
    }

    /// 行を 1 つ読む
    static func nextLine(_ iterator: inout AsyncThrowingStream<Data, any Error>.Iterator) async throws -> String? {
        try await iterator.next(isolation: #isolation).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: 送受信

    @Test func writtenLinesComeBack() async throws {
        let process = try await runner.launch(shell("exec cat"))
        var lines = process.stdoutLines.makeAsyncIterator()
        try await process.write(Data("first\n".utf8))
        #expect(try await Self.nextLine(&lines) == "first")
        try await process.write(Data(#"{"type":"日本語"}"#.utf8) + Data("\n".utf8))
        #expect(try await Self.nextLine(&lines) == #"{"type":"日本語"}"#)
        await process.closeStandardInput()
        #expect(try await Self.nextLine(&lines) == nil)
        #expect(await process.waitUntilExit() == .exited(0))
    }

    @Test func linesAreSplitOnNewlineOnly() async throws {
        // \r\n の \r は除く。空の行は渡さない。行の中の \r は区切りにしない。区切りのない最後の行も渡す
        let process = try await runner.launch(shell(#"printf 'a\r\n\n\nb\rc\nlast'"#))
        #expect(try await Self.collect(process.stdoutLines) == ["a", "b\rc", "last"])
        #expect(await process.waitUntilExit() == .exited(0))
    }

    @Test func manyWritesKeepTheirOrder() async throws {
        let process = try await runner.launch(shell("exec cat"))
        for index in 0..<500 {
            try await process.write(Data("\(index)\n".utf8))
        }
        await process.closeStandardInput()
        #expect(try await Self.collect(process.stdoutLines) == (0..<500).map(String.init))
        #expect(await process.waitUntilExit() == .exited(0))
    }

    @Test func standardOutputAndStandardErrorAreReadSeparately() async throws {
        let process = try await runner.launch(shell("echo out1; echo err1 >&2; echo out2; printf 'err2\\rerr3' >&2"))
        async let output = Self.collect(process.stdoutLines)
        async let error = Self.collect(process.stderrLines)
        #expect(try await output == ["out1", "out2"])
        // 標準エラーは短命な実行の進捗と同じく \r も区切りにする
        #expect(try await error == ["err1", "err2", "err3"])
        let tail = await process.standardErrorTail()
        #expect(String(decoding: tail.bytes, as: UTF8.self) == "err1\nerr2\rerr3")
        #expect(!tail.isTruncated)
    }

    @Test func standardErrorKeepsOnlyTheTail() async throws {
        let limits = LaunchLimits(maximumLineLength: 1024, standardErrorTail: 1000)
        let process = try await runner.launch(shell("seq 1 200000 >&2"), limits: limits)
        #expect(await process.waitUntilExit() == .exited(0))
        let expected = (1...200_000).map { "\($0)\n" }.joined()
        let tail = await process.standardErrorTail()
        #expect(tail.isTruncated)
        #expect(String(decoding: tail.bytes, as: UTF8.self) == String(expected.suffix(1000)))
    }

    @Test func exitStatusIsReported() async throws {
        let process = try await runner.launch(shell("exit 3"))
        #expect(try await Self.collect(process.stdoutLines).isEmpty)
        #expect(await process.waitUntilExit() == .exited(3))
        // 終わった後の terminate は何も送らずに同じ状態を返す
        #expect(await process.terminate(grace: .seconds(1)) == .exited(3))
    }

    // MARK: 1 行の上限

    @Test func lineAtTheLimitIsDelivered() async throws {
        let limits = LaunchLimits(maximumLineLength: 100_000, standardErrorTail: 1024)
        let process = try await runner.launch(shell("head -c 100000 /dev/zero | tr '\\0' a; echo; echo next"), limits: limits)
        let lines = try await Self.collect(process.stdoutLines)
        #expect(lines == [String(repeating: "a", count: 100_000), "next"])
        #expect(await process.waitUntilExit() == .exited(0))
    }

    @Test func lineOverTheLimitEndsTheStreamAndTerminatesTheProcess() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let limits = LaunchLimits(maximumLineLength: 99_999, standardErrorTail: 1024)
            let script = #"echo $$ >> "$PIDFILE"; echo before; head -c 100000 /dev/zero | tr '\0' a; echo; exec sleep 60"#
            let process = try await runner.launch(shell(script, environment: ["PIDFILE": pidFile.path]), limits: limits)
            var lines = process.stdoutLines.makeAsyncIterator()
            #expect(try await Self.nextLine(&lines) == "before")
            await #expect(throws: ProcessError.lineLengthExceeded(limit: 99_999)) {
                try await Self.nextLine(&lines)
            }
            #expect(await process.waitUntilExit() == .signaled(SIGTERM))
            try await expectAllGone(pidFile.pids())
        }
    }

    // MARK: 標準入力が閉じた後の書き込み

    @Test func writeAfterTheProcessExitedThrows() async throws {
        let process = try await runner.launch(shell("exit 0"))
        #expect(await process.waitUntilExit() == .exited(0))
        await #expect(throws: ProcessError.self) {
            try await process.write(Data("ignored\n".utf8))
        }
    }

    @Test func writeAfterTheChildClosedStandardInputThrowsWithoutSIGPIPE() async throws {
        let process = try await runner.launch(shell("exec 0<&-; echo closed; exec sleep 60"))
        defer { Task { _ = await process.terminate(grace: .milliseconds(100)) } }
        var lines = process.stdoutLines.makeAsyncIterator()
        #expect(try await Self.nextLine(&lines) == "closed")
        // SIGPIPE が既定の動作（終了）のままでも、テストのプロセスは終わらずにエラーが返る
        await #expect(throws: ProcessError.ioFailed(errno: EPIPE)) {
            try await process.write(Data("ignored\n".utf8))
        }
        #expect(await process.terminate(grace: .milliseconds(500)) == .signaled(SIGTERM))
    }

    @Test func writeAfterClosingStandardInputThrows() async throws {
        let process = try await runner.launch(shell("exec cat"))
        await process.closeStandardInput()
        await process.closeStandardInput()   // 2 回目は何もしない
        await #expect(throws: ProcessError.ioFailed(errno: EPIPE)) {
            try await process.write(Data("ignored\n".utf8))
        }
        #expect(await process.waitUntilExit() == .exited(0))
    }

    // MARK: 終了

    @Test(arguments: ["family", "term-ignoring-descendant", "term-ignoring-leader"])
    func terminateEndsTheWholeProcessGroup(kind: String) async throws {
        let (script, count) = switch kind {
        case "family": (ProcessTerminationTests.familyScript, 4)
        case "term-ignoring-descendant": (ProcessTerminationTests.termIgnoringDescendantScript, 2)
        default: (ProcessTerminationTests.termIgnoringLeaderScript, 1)
        }
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let process = try await runner.launch(shell(script, environment: ["PIDFILE": pidFile.path]))
            let pids = try await pidFile.waitForPIDs(count: count)
            #expect(pids.count == count)
            #expect(pids.first == process.processIdentifier)

            let start = ContinuousClock.now
            let status = await process.terminate(grace: .milliseconds(500))
            if kind == "term-ignoring-leader" {
                // TERM が効かないので、猶予の後の KILL で終わる
                #expect(status == .signaled(SIGKILL))
                #expect(ContinuousClock.now - start >= .milliseconds(500))
            } else {
                #expect(status == .signaled(SIGTERM))
            }
            try await expectAllGone(pids)
            // 終わった後は列も終わる
            #expect(try await Self.collect(process.stdoutLines).isEmpty)
        }
    }

    @Test func cancellingTheReadingTaskTerminatesTheProcessGroup() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(ProcessTerminationTests.familyScript, environment: ["PIDFILE": pidFile.path])
            let process = try await runner.launch(spec)
            let pids = try await pidFile.waitForPIDs(count: 4)
            let reader = Task { try await Self.collect(process.stdoutLines) }
            reader.cancel()
            _ = try? await reader.value
            #expect(await process.waitUntilExit() == .signaled(SIGTERM))
            try await expectAllGone(pids)
        }
    }

    @Test func normalExitLeavesBackgroundDescendantsAlone() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(#"sleep 60 & echo $! >> "$PIDFILE"; echo leader"#, environment: ["PIDFILE": pidFile.path])
            let process = try await runner.launch(spec)
            #expect(try await Self.collect(process.stdoutLines) == ["leader"])
            #expect(await process.waitUntilExit() == .exited(0))
            let pids = pidFile.pids()
            #expect(pids.count == 1)
            #expect(pids.allSatisfy(isAlive))
        }
    }

    // MARK: 起動の失敗

    @Test func missingExecutableThrowsExecutableNotFound() async throws {
        let missing = URL(filePath: "/nonexistent/claude")
        var spec = shell("true")
        spec.executable = missing
        await #expect(throws: ProcessError.executableNotFound(missing)) {
            try await runner.launch(spec)
        }
    }

    @Test func nonExecutableFileThrowsExecutableNotRunnable() async throws {
        try await withTemporaryDirectory { directory in
            let file = directory.appending(path: "not-executable")
            try Data("#!/bin/sh\n".utf8).write(to: file)
            var spec = shell("true")
            spec.executable = file
            await #expect(throws: ProcessError.executableNotRunnable(file)) {
                try await runner.launch(spec)
            }
        }
    }

    @Test func missingWorkingDirectoryThrows() async throws {
        let missing = URL(filePath: "/nonexistent-\(UUID().uuidString)", directoryHint: .isDirectory)
        await #expect(throws: ProcessError.workingDirectoryUnavailable(missing)) {
            try await runner.launch(shell("true", in: missing))
        }
    }

    @Test func cancelledTaskDoesNotLaunch() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            let spec = shell(#"echo $$ >> "$PIDFILE""#, environment: ["PIDFILE": pidFile.path])
            let runner = runner
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await runner.launch(spec)
            }
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
            #expect(pidFile.pids().isEmpty)
        }
    }

    // MARK: 行の分け方

    @Test func newlineSplitterKeepsLongLinesWhole() throws {
        var splitter = NewlineSplitter(maximumLineLength: 8)
        var lines: [String] = []
        let emit = { (line: Data) in lines.append(String(decoding: line, as: UTF8.self)) }
        try Data("12345".utf8).withUnsafeBytes { try splitter.append($0, emit: emit) }
        try Data("678\nab\r".utf8).withUnsafeBytes { try splitter.append($0, emit: emit) }
        try Data("\ncd".utf8).withUnsafeBytes { try splitter.append($0, emit: emit) }
        splitter.finish(emit: emit)
        #expect(lines == ["12345678", "ab", "cd"])

        var overLimit = NewlineSplitter(maximumLineLength: 8)
        #expect(throws: NewlineSplitter.LineLengthExceeded.self) {
            try Data("123456789\n".utf8).withUnsafeBytes { try overLimit.append($0, emit: emit) }
        }
    }
}
