import Darwin
import Foundation
@testable import ProcessKit
import Synchronization
import Testing

/// 受け取った行を集める
final class LineCollector: Sendable {
    private let storage = Mutex<[String]>([])

    var lines: [String] { storage.withLock { $0 } }

    func append(_ line: Data) {
        storage.withLock { $0.append(String(decoding: line, as: UTF8.self)) }
    }
}

/// 標準エラーを行に分けること（設計書 4.1）
struct LineSplitterTests {
    @Test func splitsOnLineFeedAndCarriageReturn() {
        let lines = LineSplitter.lines(in: Data("a\rb\nc\r\n\n\rd".utf8))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["a", "b", "c", "d"])
    }

    @Test func emptyOutputHasNoLines() {
        #expect(LineSplitter.lines(in: Data()).isEmpty)
        #expect(LineSplitter.lines(in: Data("\r\n\n\r".utf8)).isEmpty)
    }

    @Test func lastLineWithoutBreakIsDelivered() {
        let lines = LineSplitter.lines(in: Data("one\ntwo".utf8))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["one", "two"])
    }

    @Test func longLineIsSplitAtTheMaximumLength() {
        let lines = LineSplitter.lines(in: Data("abcdefghij\nxy".utf8), maximumLineLength: 4)
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["abcd", "efgh", "ij", "xy"])
    }

    @Test func chunkBoundariesDoNotChangeTheLines() {
        let text = Data("Counting:  1%\rCounting: 50%\rCounting: 100%, done.\r\nremote: ok\nend".utf8)
        let whole = LineSplitter.lines(in: text)
        var splitter = LineSplitter()
        var pieces: [Data] = []
        for byte in text {
            withUnsafeBytes(of: byte) { splitter.append($0) { pieces.append($0) } }
        }
        splitter.finish { pieces.append($0) }
        #expect(pieces == whole)
        #expect(whole.count == 5)
    }

    @Test func multiByteCharactersAreKept() {
        let lines = LineSplitter.lines(in: Data("受信中 50%\r受信中 100%\n".utf8))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["受信中 50%", "受信中 100%"])
    }
}

/// 進捗を受け取りながらの短命な実行（設計書 4.1）
struct ProcessRunnerProgressTests {
    let runner = ProcessRunner(terminationGracePeriod: .milliseconds(500))

    @Test func deliversStandardErrorLinesAndReturnsTheResult() async throws {
        let collector = LineCollector()
        let script = #"""
            printf 'Counting:  50%%\rCounting: 100%%, done.\n' >&2
            echo out
            printf 'remote: hello\r\nlast' >&2
            exit 3
            """#
        let result = try await runner.run(shell(script), limits: .standard, timeout: .seconds(30)) {
            collector.append($0)
        }
        #expect(collector.lines == ["Counting:  50%", "Counting: 100%, done.", "remote: hello", "last"])
        #expect(result.status == .exited(3))
        #expect(result.standardOutputText == "out\n")
        #expect(result.standardErrorText == "Counting:  50%\rCounting: 100%, done.\nremote: hello\r\nlast")
    }

    @Test func linesArriveWhileTheProcessIsRunning() async throws {
        try await withTemporaryDirectory { directory in
            let go = directory.appending(path: "go")
            let collector = LineCollector()
            // 最初の行を受け取ったらファイルを作り、子プロセスはそれを待ってから次の行を書く
            let script = #"""
                printf 'first\r' >&2
                while [ ! -f "$GO" ]; do sleep 0.05; done
                printf 'second\n' >&2
                """#
            let spec = shell(script, environment: ["GO": go.path(percentEncoded: false)])
            _ = try await runner.run(spec, limits: .standard, timeout: .seconds(30)) { line in
                collector.append(line)
                if String(decoding: line, as: UTF8.self) == "first" {
                    FileManager.default.createFile(atPath: go.path(percentEncoded: false), contents: nil)
                }
            }
            #expect(collector.lines == ["first", "second"])
        }
    }

    @Test func linesAreCompleteEvenWhenTheTailIsTruncated() async throws {
        let collector = LineCollector()
        let limits = OutputLimits(standardOutput: 1024, standardError: 8)
        let result = try await runner.run(
            shell(#"printf 'alpha\rbravo\rcharlie\n' >&2"#),
            limits: limits,
            timeout: .seconds(30)
        ) {
            collector.append($0)
        }
        #expect(collector.lines == ["alpha", "bravo", "charlie"])
        #expect(result.standardErrorText == "charlie\n")
        #expect(result.isStandardErrorTruncated)
    }

    @Test func standardOutputOverLimitThrows() async throws {
        let collector = LineCollector()
        let limits = OutputLimits(standardOutput: 16, standardError: 1024)
        await #expect(throws: ProcessError.outputLimitExceeded(limit: 16)) {
            try await runner.run(
                shell(#"printf 'start\n' >&2; head -c 100000 /dev/zero"#),
                limits: limits,
                timeout: .seconds(30)
            ) {
                collector.append($0)
            }
        }
    }

    @Test func timeoutTerminatesTheProcessGroupAfterDeliveringLines() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let collector = LineCollector()
            let script = #"""
                echo $$ >> "$PIDFILE"
                sleep 60 & echo $! >> "$PIDFILE"
                printf 'Receiving objects:  10%%\r' >&2
                wait
                """#
            let spec = shell(script, environment: ["PIDFILE": pidFile.path])
            await #expect(throws: ProcessError.timedOut(.seconds(2))) {
                try await runner.run(spec, limits: .standard, timeout: .seconds(2)) {
                    collector.append($0)
                }
            }
            #expect(collector.lines == ["Receiving objects:  10%"])
            let pids = pidFile.pids()
            #expect(pids.count == 2)
            try await expectAllGone(pids)
        }
    }

    @Test func cancellationTerminatesTheProcessGroup() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let collector = LineCollector()
            let script = #"""
                echo $$ >> "$PIDFILE"
                sleep 60 & echo $! >> "$PIDFILE"
                printf 'Writing objects:  50%%\r' >&2
                wait
                """#
            let spec = shell(script, environment: ["PIDFILE": pidFile.path])
            let runner = runner
            let task = Task {
                try await runner.run(spec, limits: .standard, timeout: nil) { collector.append($0) }
            }
            let pids = try await pidFile.waitForPIDs(count: 2)
            try await eventually { !collector.lines.isEmpty }

            task.cancel()
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
            #expect(collector.lines == ["Writing objects:  50%"])
            try await expectAllGone(pids)
        }
    }

    @Test func defaultImplementationSplitsTheFinishedStandardError() async throws {
        struct FinishedRunner: ProcessRunning {
            func run(_ spec: CommandSpec, limits: OutputLimits, timeout: Duration?) async throws -> CommandResult {
                CommandResult(status: .exited(0), standardOutput: Data(), standardError: Data("a\rb\nc".utf8))
            }
        }
        let collector = LineCollector()
        let result = try await FinishedRunner().run(shell("true"), limits: .standard, timeout: nil) {
            collector.append($0)
        }
        #expect(collector.lines == ["a", "b", "c"])
        #expect(result.isSuccess)
    }
}
