import Foundation
import os

/// アプリの終了の流れ（設計書 2.2）。
///
/// `applicationShouldTerminate` で `.terminateLater` を返し、段階を順に動かしてから
/// `reply(toApplicationShouldTerminate:)` で答える。どれかの段階が `.cancel` を返すと、終了しない。
///
/// 段階の順序:
/// 1. 未保存の確認（T12）。キャンセルされたら `.cancel`
/// 2. エージェントの終了（T76）。作業中なら確かめ、キャンセルされたら `.cancel`。上限の時間を過ぎたら待たずに進む
/// 3. 状態の保存（T03）。上限の時間を過ぎたら待たずに進む
///
/// すべての段階が進んだら、終了を許す直前に `isReadyToTerminate`（同期）で確かめ、偽なら段階を最初からやり直す
/// （確認の後の段階の間に生まれた未保存の変更を、確かめないまま終了で失わないため。T12）。確かめが真なら
/// `await` を挟まずに true を返すので、呼び出し元は実行ループに戻らずに終了を許せる。
final class TerminationFlow {
    enum Decision: Equatable {
        /// 次の段階に進む
        case proceed
        /// 終了をやめる
        case cancel
    }

    struct Step {
        /// ログに出す名前
        var name: String
        var run: @MainActor () async -> Decision
    }

    let steps: [Step]
    /// 終了を許す直前の確かめ。偽なら段階を最初からやり直す
    let isReadyToTerminate: @MainActor () -> Bool
    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.termination")

    init(steps: [Step], isReadyToTerminate: @escaping @MainActor () -> Bool = { true }) {
        self.steps = steps
        self.isReadyToTerminate = isReadyToTerminate
    }

    /// 段階を順に動かす。終了してよければ true（最後の確かめから await を挟まずに返す）
    func run() async -> Bool {
        while true {
            for step in steps {
                if await step.run() == .cancel {
                    logger.info("Termination was cancelled at step \(step.name, privacy: .public)")
                    return false
                }
            }
            if isReadyToTerminate() {
                return true
            }
            logger.info("Unsaved changes appeared during termination. Running the steps again")
        }
    }

    // MARK: - 段階

    /// 未保存の確認の段階（T12。設計書 2.2）。`review` が false（キャンセルか保存の失敗）なら `.cancel`
    static func reviewUnsavedChangesStep(review: @escaping @MainActor () async -> Bool) -> Step {
        Step(name: "review-unsaved-changes") {
            await review() ? .proceed : .cancel
        }
    }

    /// エージェントの終了の上限の時間（T76）。CLI はプロセスグループごと KILL まで送るので、普段は猶予のうちに終わる
    static let agentStoppingTimeout: Duration = .seconds(5)

    /// エージェントを終える段階（T76。設計書 2.2 の「エージェントの終了」）。`confirm` が false（キャンセル）なら `.cancel`。
    /// 続けるなら `stop` を始め、`timeout` を過ぎたら待たずに進む。確認の時間は上限に含めない
    static func stopAgentsStep(
        timeout: Duration = agentStoppingTimeout,
        clock: some Clock<Duration> = ContinuousClock(),
        confirm: @escaping @MainActor () async -> Bool,
        stop: @escaping @MainActor () async -> Void
    ) -> Step {
        Step(name: "stop-agents") {
            guard await confirm() else { return .cancel }
            let finished = await runWithTimeout(timeout, clock: clock, operation: stop)
            if !finished {
                Logger(subsystem: AppLog.subsystem, category: "App.termination")
                    .error("Stopping the agents did not finish within the time limit")
            }
            return .proceed
        }
    }

    /// 状態の保存の上限の時間。状態のファイルは小さいので、普段は一瞬で終わる
    static let stateSavingTimeout: Duration = .seconds(3)

    /// 状態を保存する段階。`timeout` を過ぎたら待たずに進む（保存が終わらなくても終了できるように）。常に `.proceed`
    static func savingStep(
        timeout: Duration = stateSavingTimeout,
        clock: some Clock<Duration> = ContinuousClock(),
        save: @escaping @MainActor () async -> Void
    ) -> Step {
        Step(name: "save-state") {
            let finished = await runWithTimeout(timeout, clock: clock, operation: save)
            if !finished {
                Logger(subsystem: AppLog.subsystem, category: "App.termination")
                    .error("Saving workspace state did not finish within the time limit")
            }
            return .proceed
        }
    }

    /// `operation` を始め、終わるか `timeout` が過ぎるまで待つ。時間内に終わったら true。
    /// 時間を過ぎても `operation` は止めない（書きかけの状態のファイルは、アトミックな書き込みなので壊れない）。
    static func runWithTimeout(
        _ timeout: Duration,
        clock: some Clock<Duration>,
        operation: @escaping @MainActor () async -> Void
    ) async -> Bool {
        let race = TimeoutRace()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            race.continuation = continuation
            Task { @MainActor in
                await operation()
                race.finish(true)
            }
            race.timer = Task { @MainActor in
                try? await clock.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                race.finish(false)
            }
        }
    }
}

/// 先に終わったほうの結果で 1 回だけ再開する
@MainActor
private final class TimeoutRace {
    var continuation: CheckedContinuation<Bool, Never>?
    var timer: Task<Void, Never>?

    func finish(_ finished: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        continuation.resume(returning: finished)
    }
}
