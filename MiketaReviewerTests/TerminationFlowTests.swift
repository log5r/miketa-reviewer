import AppKit
import Foundation
@testable import MiketaReviewer
import Testing

/// 終了の流れ（設計書 2.2）。
@MainActor
struct TerminationFlowTests {
    @Test func runsStepsInOrderAndTerminates() async {
        var log: [String] = []
        let flow = TerminationFlow(steps: [
            TerminationFlow.Step(name: "a") { log.append("a"); return .proceed },
            TerminationFlow.Step(name: "b") { log.append("b"); return .proceed },
        ])

        #expect(await flow.run())
        #expect(log == ["a", "b"])
    }

    /// 段階が中止を返すと、後の段階（状態の保存など）は動かず、終了しない（T12 の未保存の確認のキャンセル）。
    @Test func cancelledStepStopsTermination() async {
        var log: [String] = []
        let flow = TerminationFlow(steps: [
            TerminationFlow.Step(name: "confirm") { log.append("confirm"); return .cancel },
            TerminationFlow.Step(name: "save") { log.append("save"); return .proceed },
        ])

        #expect(await flow.run() == false)
        #expect(log == ["confirm"])
    }

    /// 最後の確かめが偽なら、段階を最初からやり直す。やり直しで中止されたら終了しない（T12）
    @Test func notReadyToTerminateRunsTheStepsAgain() async {
        var log: [String] = []
        var checks = 0
        var answers: [TerminationFlow.Decision] = [.proceed, .proceed]
        let flow = TerminationFlow(
            steps: [
                TerminationFlow.Step(name: "review") { log.append("review"); return answers.removeFirst() },
                TerminationFlow.Step(name: "save") { log.append("save"); return .proceed },
            ],
            isReadyToTerminate: { checks += 1; return checks >= 2 }
        )

        #expect(await flow.run())
        #expect(log == ["review", "save", "review", "save"])

        log = []
        checks = 0
        answers = [.proceed, .cancel]
        #expect(await flow.run() == false)
        #expect(log == ["review", "save", "review"])
    }

    @Test func savingStepWaitsForSaveToFinish() async {
        var saved = false
        let step = TerminationFlow.savingStep(timeout: .seconds(10)) {
            try? await Task.sleep(for: .milliseconds(20))
            saved = true
        }

        #expect(await step.run() == .proceed)
        #expect(saved)
    }

    /// 保存が上限の時間を過ぎても終わらなければ、待たずに進む（終了できなくならない）。
    /// 保存は `release()` まで終わらないので、段階が戻ること自体が「待たずに進んだ」ことを示す。
    /// かかった実時間は確かめない（並行するテストでメインアクターが混むと、50 ミリ秒の上限でも数秒かかる）。
    @Test func savingStepProceedsAfterTimeout() async {
        let hang = HangingOperation()
        let step = TerminationFlow.savingStep(timeout: .milliseconds(50)) {
            await hang.wait()
        }

        #expect(await step.run() == .proceed)
        hang.release()
    }

    @Test func runWithTimeoutReportsWhetherOperationFinished() async {
        #expect(await TerminationFlow.runWithTimeout(.seconds(10), clock: ContinuousClock()) {})
        let hang = HangingOperation()
        #expect(await TerminationFlow.runWithTimeout(.milliseconds(20), clock: ContinuousClock()) { await hang.wait() } == false)
        hang.release()
    }

    /// アプリの終了の流れは、未保存の確認（T12）、エージェントの終了（T76）、状態の保存の順に動く。
    @Test func appTerminationFlowReviewsUnsavedChangesThenSavesWorkspaceState() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.terminationFlow.steps.map(\.name) == ["review-unsaved-changes", "stop-agents", "save-state"])
    }

    /// エージェントの終了の段階は、確認でキャンセルされたら終えずに終了をやめる（T76）
    @Test func stopAgentsStepCancelsWithoutStoppingWhenNotConfirmed() async {
        var stops = 0
        let step = TerminationFlow.stopAgentsStep { false } stop: { stops += 1 }
        #expect(await step.run() == .cancel)
        #expect(stops == 0)
    }

    /// 続けるなら、終わるのを待ってから進む。確認にかかった時間は上限に含めない
    @Test func stopAgentsStepWaitsForAgentsToStop() async {
        var stopped = false
        let step = TerminationFlow.stopAgentsStep(timeout: .seconds(10)) {
            try? await Task.sleep(for: .milliseconds(20))
            return true
        } stop: {
            try? await Task.sleep(for: .milliseconds(20))
            stopped = true
        }

        #expect(await step.run() == .proceed)
        #expect(stopped)
    }

    /// 終わらなければ、上限の時間を過ぎたら待たずに進む（終了できなくならない）
    @Test func stopAgentsStepProceedsAfterTimeout() async {
        let hang = HangingOperation()
        let step = TerminationFlow.stopAgentsStep(timeout: .milliseconds(50)) { true } stop: {
            await hang.wait()
        }

        #expect(await step.run() == .proceed)
        hang.release()
    }

    /// 未保存の確認の段階は、確認がキャンセルされたら（保存に失敗したら）終了をやめる
    @Test func reviewStepCancelsWhenReviewFails() async {
        #expect(await TerminationFlow.reviewUnsavedChangesStep { false }.run() == .cancel)
        #expect(await TerminationFlow.reviewUnsavedChangesStep { true }.run() == .proceed)
    }
}

/// `release()` まで終わらない処理
@MainActor
private final class HangingOperation {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
