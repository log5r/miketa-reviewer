import Foundation
@testable import ProcessKit
import Testing

/// 子プロセスが起動した常駐プロセスが出力を引き継いだとき（設計書 4.1 の「子プロセスが終わったときの出力」、4.2）。
struct ProcessRunnerBackgroundProcessTests {
    let runner = ProcessRunner(terminationGracePeriod: .milliseconds(500))

    /// 出力を引き継いで常駐し、長の終了後に書く子。最後は exec で sleep に置き換わるので、書いた pid で終了させられる
    /// 書くのは長が出力を書き終えて終わるより十分に後にする（遅い CI では長が 5MB を書くのに 1 秒を超え、"late" が混じった）
    static let lingeringChild = """
        (sleep 3; echo late; echo late >&2; echo survived > "$MARKER"; exec sleep 30) &
        echo $! >> "$PIDFILE"
        """

    @Test func runReturnsTheWholeOutputWhenTheLeaderExits() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let marker = directory.appending(path: "survived").path(percentEncoded: false)
            let script = Self.lingeringChild + "\nhead -c 3000000 /dev/zero; head -c 2000000 /dev/zero >&2"

            let start = ContinuousClock.now
            let result = try await runner.run(
                shell(script, environment: ["PIDFILE": pidFile.path, "MARKER": marker]),
                limits: OutputLimits(standardOutput: 8 * 1024 * 1024, standardError: 8 * 1024 * 1024),
                timeout: .seconds(20)
            )

            // swift-subprocess は長の終了で読み取りを打ち切るが、長が書いた分は欠けない
            #expect(ContinuousClock.now - start < .seconds(5))
            #expect(result.standardOutput.count == 3_000_000)
            #expect(result.standardError.count == 2_000_000)
            #expect(pidFile.pids().count == 1)
        }
    }

    @Test func runDiscardingOutputLeavesTheBackgroundProcessRunning() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let marker = directory.appending(path: "survived").path(percentEncoded: false)

            let start = ContinuousClock.now
            let status = try await runner.runDiscardingOutput(
                shell(Self.lingeringChild + "\nexit 4", environment: ["PIDFILE": pidFile.path, "MARKER": marker]),
                timeout: .seconds(20)
            )

            #expect(status == .exited(4))
            #expect(ContinuousClock.now - start < .seconds(5))
            // 長の終了後に書いても SIGPIPE で終わらず、こちらも終了させない
            try await eventually(timeout: .seconds(10)) { FileManager.default.fileExists(atPath: marker) }
            #expect(pidFile.pids().count == 1)
            #expect(pidFile.pids().allSatisfy(isAlive))
        }
    }

    @Test func runDiscardingOutputTerminatesTheGroupOnTimeout() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let script = """
                echo $$ >> "$PIDFILE"
                sh -c 'trap "" TERM; sleep 60 & echo $! >> "$PIDFILE"; wait' & echo $! >> "$PIDFILE"
                wait
                """

            await #expect(throws: ProcessError.timedOut(.seconds(2))) {
                try await runner.runDiscardingOutput(
                    shell(script, environment: ["PIDFILE": pidFile.path]),
                    timeout: .seconds(2)
                )
            }
            #expect(pidFile.pids().count == 3)
            try await expectAllGone(pidFile.pids())
        }
    }

    @Test func runDiscardingOutputTerminatesTheGroupOnCancellation() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(
                #"echo $$ >> "$PIDFILE"; sleep 60 & echo $! >> "$PIDFILE"; wait"#,
                environment: ["PIDFILE": pidFile.path]
            )
            let runner = runner

            let task = Task { try await runner.runDiscardingOutput(spec, timeout: nil) }
            let pids = try await pidFile.waitForPIDs(count: 2)
            task.cancel()
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
            try await expectAllGone(pids)
        }
    }

    @Test func runDiscardingOutputReportsLaunchFailures() async throws {
        try await withTemporaryDirectory { directory in
            let missing = directory.appending(path: "no-such-executable")
            let spec = CommandSpec(executable: missing, environment: testEnvironment, workingDirectory: directory)

            await #expect(throws: ProcessError.executableNotFound(missing)) {
                try await runner.runDiscardingOutput(spec, timeout: .seconds(5))
            }
        }
    }
}
