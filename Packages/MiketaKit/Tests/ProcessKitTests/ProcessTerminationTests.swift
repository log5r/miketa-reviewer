import Darwin
import Foundation
import ProcessKit
import Testing

/// 出力の上限、タイムアウト、キャンセルでプロセスグループごと終了すること。
///
/// 子プロセスは自分と子孫の pid を `$PIDFILE` に書く。終了の後、書かれたすべての pid が消えたことを
/// 確かめる。時間に依存する確認は、条件が満たされるまで長めの上限で確かめ直す（負荷が高いときのため）。
struct ProcessTerminationTests {
    /// TERM を無視する子プロセスのテストを短くするため、猶予を短くする
    let runner = ProcessRunner(terminationGracePeriod: .milliseconds(500))

    /// 長と、子と、孫（子の sh が起こす sleep）の 4 つの pid を書いて待ち続ける
    static let familyScript = """
        echo $$ >> "$PIDFILE"
        sleep 60 & echo $! >> "$PIDFILE"
        sh -c 'sleep 60 & echo $! >> "$PIDFILE"; wait' & echo $! >> "$PIDFILE"
        wait
        """

    /// 長は TERM で終わり、TERM を無視する孫（sleep）が残る。孫は exec の前に自分の pid を書く
    static let termIgnoringDescendantScript = """
        echo $$ >> "$PIDFILE"
        sh -c 'trap "" TERM; echo $$ >> "$PIDFILE"; exec sleep 60' &
        wait
        """

    /// 長自身が TERM を無視する
    static let termIgnoringLeaderScript = """
        trap '' TERM
        echo $$ >> "$PIDFILE"
        exec sleep 60
        """

    // MARK: 出力の上限

    @Test func standardOutputWithinLimitIsReturned() async throws {
        let limits = OutputLimits(standardOutput: 1024 * 1024, standardError: 1024)
        let result = try await runner.run(shell("head -c 1048576 /dev/zero"), limits: limits, timeout: .seconds(60))
        #expect(result.standardOutput == Data(count: 1024 * 1024))
    }

    @Test func standardOutputOverLimitThrows() async throws {
        let limits = OutputLimits(standardOutput: 1024 * 1024 - 1, standardError: 1024)
        await #expect(throws: ProcessError.outputLimitExceeded(limit: 1024 * 1024 - 1)) {
            try await runner.run(shell("head -c 1048576 /dev/zero"), limits: limits, timeout: .seconds(60))
        }
    }

    @Test func endlessStandardOutputIsStoppedAtLimit() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(#"echo $$ >> "$PIDFILE"; exec yes"#, environment: ["PIDFILE": pidFile.path])
            await #expect(throws: ProcessError.outputLimitExceeded(limit: 4096)) {
                try await runner.run(spec, limits: OutputLimits(standardOutput: 4096, standardError: 1024), timeout: nil)
            }
            try await expectAllGone(pidFile.pids())
        }
    }

    @Test func standardErrorKeepsOnlyTheTail() async throws {
        let limits = OutputLimits(standardOutput: 1024, standardError: 1000)
        let result = try await runner.run(shell("seq 1 200000 >&2"), limits: limits, timeout: .seconds(60))
        let expected = (1...200_000).map { "\($0)\n" }.joined()
        #expect(result.status == .exited(0))
        #expect(result.isStandardErrorTruncated)
        #expect(result.standardErrorText == String(expected.suffix(1000)))
    }

    @Test func standardErrorWithinLimitIsNotTruncated() async throws {
        let limits = OutputLimits(standardOutput: 1024, standardError: 588_895)   // seq 1 100000 の長さ
        let result = try await runner.run(shell("seq 1 100000 >&2"), limits: limits, timeout: .seconds(60))
        #expect(!result.isStandardErrorTruncated)
        #expect(result.standardError.count == 588_895)
    }

    // MARK: タイムアウト

    @Test func timeoutTerminatesTheWholeProcessGroup() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(Self.familyScript, environment: ["PIDFILE": pidFile.path])
            await #expect(throws: ProcessError.timedOut(.seconds(3))) {
                try await runner.run(spec, limits: .standard, timeout: .seconds(3))
            }
            let pids = pidFile.pids()
            #expect(pids.count == 4)
            try await expectAllGone(pids)
        }
    }

    @Test func timeoutKillsDescendantThatIgnoresTerm() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(Self.termIgnoringDescendantScript, environment: ["PIDFILE": pidFile.path])
            await #expect(throws: ProcessError.timedOut(.seconds(3))) {
                try await runner.run(spec, limits: .standard, timeout: .seconds(3))
            }
            let pids = pidFile.pids()
            #expect(pids.count == 2)
            try await expectAllGone(pids)
        }
    }

    @Test func timeoutKillsLeaderThatIgnoresTerm() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(Self.termIgnoringLeaderScript, environment: ["PIDFILE": pidFile.path])
            let start = ContinuousClock.now
            await #expect(throws: ProcessError.timedOut(.seconds(2))) {
                try await runner.run(spec, limits: .standard, timeout: .seconds(2))
            }
            // TERM が効かないので、猶予（0.5 秒）の後の KILL で終わる
            #expect(ContinuousClock.now - start >= .milliseconds(2500))
            let pids = pidFile.pids()
            #expect(pids.count == 1)
            try await expectAllGone(pids)
        }
    }

    @Test func nilTimeoutDoesNotStopTheProcess() async throws {
        let result = try await runner.run(shell("sleep 1; echo done"), limits: .standard, timeout: nil)
        #expect(result.standardOutputText == "done\n")
    }

    // MARK: キャンセル

    @Test(arguments: ["family", "term-ignoring-descendant", "term-ignoring-leader"])
    func cancellationTerminatesTheWholeProcessGroup(kind: String) async throws {
        let (script, count) = switch kind {
        case "family": (Self.familyScript, 4)
        case "term-ignoring-descendant": (Self.termIgnoringDescendantScript, 2)
        default: (Self.termIgnoringLeaderScript, 1)
        }
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let spec = shell(script, environment: ["PIDFILE": pidFile.path])
            let runner = runner
            // タイムアウトなし（fetch / pull / push と同じ）。キャンセルだけで止まることを確かめる
            let task = Task { try await runner.run(spec, limits: .standard, timeout: nil) }
            let pids = try await pidFile.waitForPIDs(count: count)
            #expect(pids.count == count)

            task.cancel()
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
            try await expectAllGone(pids)
        }
    }

    @Test func cancelledTaskDoesNotStartProcess() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            let spec = shell(#"echo $$ >> "$PIDFILE""#, environment: ["PIDFILE": pidFile.path])
            let runner = runner
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await runner.run(spec)
            }
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
            #expect(pidFile.pids().isEmpty)
        }
    }

    // MARK: 正常に終わったとき

    @Test func normalExitLeavesBackgroundDescendantsAlone() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            // 孫は標準出力を持ったまま残る。長が終われば、出力の終わりを待たずに戻る
            let spec = shell(#"sleep 60 & echo $! >> "$PIDFILE"; echo leader"#, environment: ["PIDFILE": pidFile.path])
            let start = ContinuousClock.now
            let result = try await runner.run(spec, limits: .standard, timeout: .seconds(50))
            #expect(ContinuousClock.now - start < .seconds(50))
            #expect(result.status == .exited(0))
            #expect(result.standardOutputText == "leader\n")
            let pids = pidFile.pids()
            #expect(pids.count == 1)
            #expect(pids.allSatisfy(isAlive))
        }
    }
}
