import Darwin

/// 子プロセスとそのプロセスグループを扱う低水準の関数（設計書 4.1 の「終了の手順」）。
///
/// 子プロセスは `createSession = true` で起動するので、プロセスグループ ID は子プロセスの pid と同じになる。
/// ここの関数は、swift-subprocess が子プロセスを回収（reap）する前、つまり実行の本体の中でだけ呼ぶ。
/// 回収されるまでは子プロセスがゾンビとして残るので、pid とグループ ID がほかのプロセスに再利用されない。
enum ProcessGroup {
    /// 子プロセスが終わったか。回収はしない（`WNOWAIT`）。回収は swift-subprocess が行う
    static func hasExited(_ leader: pid_t) -> Bool {
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(leader), &info, WEXITED | WNOHANG | WNOWAIT)
        if result != 0 {
            // ECHILD など。待てる子プロセスがない以上、終わったものとして扱う
            return true
        }
        return info.si_pid == leader
    }

    /// グループに、長（`leader`）のほかに生きたプロセスがあるか。ゾンビの長はグループに数えられるので除く
    static func hasOtherMembers(_ leader: pid_t) -> Bool {
        var pids = [pid_t](repeating: 0, count: 64)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listpgrppids(leader, buffer.baseAddress, Int32(buffer.count))
        }
        guard count > 0 else { return false }
        return pids.prefix(Int(count)).contains { $0 != 0 && $0 != leader }
    }

    /// グループへシグナルを送る。グループがもうなければ何もしない
    static func sendSignal(_ signal: Int32, to leader: pid_t) {
        _ = killpg(leader, signal)
    }

    /// グループを終了する。`sendTerminate` が真なら TERM を送り、猶予のうちにグループのすべてのプロセスが
    /// 終わらなければ KILL を送る。最後に長の終了を待つ（回収はしない）。
    ///
    /// Task のキャンセルでは中断しない。キャンセルされた Task から呼んでも、終了を見届けてから戻る。
    ///
    /// - Parameter sendTerminate: 偽なら TERM を送らない。Task のキャンセルでは、swift-subprocess の
    ///   `teardownSequence` が同時に TERM を送るので、重ねて送らないために使う
    static func terminate(_ leader: pid_t, sendTerminate: Bool, gracePeriod: Duration) async {
        await Task {
            if sendTerminate {
                sendSignal(SIGTERM, to: leader)
            }
            let deadline = ContinuousClock.now + gracePeriod
            while ContinuousClock.now < deadline {
                if hasExited(leader) && !hasOtherMembers(leader) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            // swift-subprocess の teardownSequence は長が終わると打ち切るので、TERM を無視する孫プロセスには
            // KILL が届かない。ここで長の終了にかかわらずグループへ送る
            sendSignal(SIGKILL, to: leader)
            while !hasExited(leader) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }.value
    }

    /// 子プロセスが終わるのを待つ。Task がキャンセルされたら false を返す
    static func waitForExit(_ leader: pid_t) async -> Bool {
        var interval = Duration.milliseconds(1)
        while !hasExited(leader) {
            do {
                try await Task.sleep(for: interval)
            } catch {
                return false
            }
            interval = min(interval * 2, .milliseconds(50))
        }
        return true
    }
}
