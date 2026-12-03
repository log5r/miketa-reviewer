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
    @Test func savingStepProceedsAfterTimeout() async {
        let hang = HangingOperation()
        let step = TerminationFlow.savingStep(timeout: .milliseconds(50)) {
            await hang.wait()
        }
        let start = ContinuousClock.now

        #expect(await step.run() == .proceed)
        #expect(ContinuousClock.now - start < .seconds(5))
        hang.release()
    }

    @Test func runWithTimeoutReportsWhetherOperationFinished() async {
        #expect(await TerminationFlow.runWithTimeout(.seconds(10), clock: ContinuousClock()) {})
        let hang = HangingOperation()
        #expect(await TerminationFlow.runWithTimeout(.milliseconds(20), clock: ContinuousClock()) { await hang.wait() } == false)
        hang.release()
    }

    /// アプリの終了の流れは、未保存の確認（T12）の後に状態を保存する。
    @Test func appTerminationFlowReviewsUnsavedChangesThenSavesWorkspaceState() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.terminationFlow.steps.map(\.name) == ["review-unsaved-changes", "save-state"])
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
