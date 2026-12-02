import AppKit
@testable import MiketaReviewer
import Testing

/// ウェルカムウィンドウを出すかの判定と、起動時の出来事の待ち合わせ（WS-04。設計書 2.2）。
@MainActor
struct WelcomeWindowPolicyTests {
    // MARK: - 起動時

    /// 開くものが何もない起動でだけ出す。どの事実の組み合わせでも、1 つでも当たれば出さない
    @Test(arguments: 0..<16)
    func launchShowsOnlyWhenNothingToOpen(bits: Int) {
        let state = WelcomeWindowPolicy.LaunchState(
            isUnitTestHost: bits & 1 != 0,
            hasLaunchArgumentFolders: bits & 2 != 0,
            receivedOpenRequest: bits & 4 != 0,
            hasWorkspaceWindows: bits & 8 != 0
        )
        #expect(WelcomeWindowPolicy.shouldShowAtLaunch(state) == (bits == 0))
    }

    @Test func launchWithNothingToOpenShows() {
        #expect(WelcomeWindowPolicy.shouldShowAtLaunch(.init()))
    }

    @Test func launchWithRestoredWindowDoesNotShow() {
        #expect(!WelcomeWindowPolicy.shouldShowAtLaunch(.init(hasWorkspaceWindows: true)))
    }

    @Test func launchWithLaunchArgumentDoesNotShow() {
        #expect(!WelcomeWindowPolicy.shouldShowAtLaunch(.init(hasLaunchArgumentFolders: true)))
    }

    @Test func launchWithOpenRequestFromDockOrFinderDoesNotShow() {
        #expect(!WelcomeWindowPolicy.shouldShowAtLaunch(.init(receivedOpenRequest: true)))
    }

    @Test func unitTestHostNeverShowsAtLaunch() {
        #expect(!WelcomeWindowPolicy.shouldShowAtLaunch(.init(isUnitTestHost: true)))
    }

    // MARK: - Dock のアイコンを押したとき

    @Test(arguments: 0..<8)
    func reopenShowsOnlyWithoutAnyWindow(bits: Int) {
        let state = WelcomeWindowPolicy.ReopenState(
            isUnitTestHost: bits & 1 != 0,
            hasVisibleWindows: bits & 2 != 0,
            hasWorkspaceWindows: bits & 4 != 0
        )
        #expect(WelcomeWindowPolicy.shouldShowOnReopen(state) == (bits == 0))
    }

    @Test func reopenWithoutWindowsShows() {
        #expect(WelcomeWindowPolicy.shouldShowOnReopen(.init(hasVisibleWindows: false, hasWorkspaceWindows: false)))
    }

    /// 見えているウィンドウ（ウェルカムウィンドウ自身、しまってあるウィンドウを含む）があれば AppKit に任せる
    @Test func reopenWithVisibleWindowsDoesNotShow() {
        #expect(!WelcomeWindowPolicy.shouldShowOnReopen(.init(hasVisibleWindows: true)))
    }

    @Test func reopenWithHiddenWorkspaceWindowDoesNotShow() {
        #expect(!WelcomeWindowPolicy.shouldShowOnReopen(.init(hasVisibleWindows: false, hasWorkspaceWindows: true)))
    }

    // MARK: - 起動時の出来事の待ち合わせ

    /// 予約した処理を手で進める
    @MainActor
    private final class ManualScheduler {
        var pending: [@MainActor () -> Void] = []

        func schedule(_ work: @escaping @MainActor () -> Void) {
            pending.append(work)
        }

        func runAll() {
            let works = pending
            pending.removeAll()
            works.forEach { $0() }
        }
    }

    private func makeGate(_ scheduler: ManualScheduler, record: @escaping (Bool) -> Void) -> LaunchWelcomeGate {
        LaunchWelcomeGate(schedule: { scheduler.schedule($0) }, evaluate: { record($0) })
    }

    /// 開くものがない起動: 復元の通知が先、applicationDidFinishLaunching が後
    @Test func evaluatesOnceAfterBothEventsOnNextTurn() {
        let scheduler = ManualScheduler()
        var results: [Bool] = []
        let gate = makeGate(scheduler) { results.append($0) }

        gate.noteDidFinishRestoringWindows()
        #expect(scheduler.pending.isEmpty)
        gate.noteDidFinishLaunching()
        #expect(results.isEmpty, "The decision waits for the next turn of the main queue")
        scheduler.runAll()

        #expect(results == [false])
        #expect(gate.hasEvaluated)
    }

    /// 復元のある起動: 復元の通知が applicationDidFinishLaunching の後に来る
    @Test func waitsForRestorationThatFinishesAfterLaunch() {
        let scheduler = ManualScheduler()
        var results: [Bool] = []
        let gate = makeGate(scheduler) { results.append($0) }

        gate.noteDidFinishLaunching()
        scheduler.runAll()
        #expect(results.isEmpty)

        gate.noteDidFinishRestoringWindows()
        scheduler.runAll()
        #expect(results == [false])
    }

    /// Finder や Dock から開く要求での起動（復元なし）: 開く要求は applicationDidFinishLaunching より前
    @Test func openRequestBeforeLaunchFinishesIsReported() {
        let scheduler = ManualScheduler()
        var results: [Bool] = []
        let gate = makeGate(scheduler) { results.append($0) }

        gate.noteDidFinishRestoringWindows()
        gate.noteOpenRequest()
        gate.noteDidFinishLaunching()
        scheduler.runAll()

        #expect(results == [true])
    }

    /// 復元と開く要求が重なった起動: 開く要求は両方の出来事の後、次の周回より前に届く
    @Test func openRequestAfterBothEventsButBeforeNextTurnIsReported() {
        let scheduler = ManualScheduler()
        var results: [Bool] = []
        let gate = makeGate(scheduler) { results.append($0) }

        gate.noteDidFinishLaunching()
        gate.noteDidFinishRestoringWindows()
        gate.noteOpenRequest()
        scheduler.runAll()

        #expect(results == [true])
    }

    /// 判定の後に届いた開く要求（Dock のメニューから開くなど）では、もう判定しない
    @Test func laterEventsDoNotEvaluateAgain() {
        let scheduler = ManualScheduler()
        var results: [Bool] = []
        let gate = makeGate(scheduler) { results.append($0) }

        gate.noteDidFinishLaunching()
        gate.noteDidFinishRestoringWindows()
        scheduler.runAll()
        gate.noteOpenRequest()
        gate.noteDidFinishRestoringWindows()
        gate.noteDidFinishLaunching()
        scheduler.runAll()

        #expect(results == [false])
        #expect(scheduler.pending.isEmpty)
    }

    /// ホストのアプリ（ユニットテストのホスト）では、起動時にウェルカムウィンドウを出していない
    @Test func hostAppDidNotShowWelcomeWindow() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.welcomeWindowController == nil)
    }
}
