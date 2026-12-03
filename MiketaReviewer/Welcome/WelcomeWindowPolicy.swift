import Foundation

/// ウェルカムウィンドウを出すかの判定（WS-04。設計書 2.2「起動時の順序とウェルカムウィンドウ」）。
///
/// UI から切り離し、判定に使う事実だけを受け取る。事実を集めるのは `AppDelegate`、起動時の出来事を待ち合わせるのは
/// `LaunchWelcomeGate`。
enum WelcomeWindowPolicy {
    /// 起動時の事実。`applicationDidFinishLaunching` と AppKit の復元の両方が済んだ後の値
    struct LaunchState: Equatable {
        /// ユニットテストのホストとして起動された（起動時にウィンドウを出さない。設計書 10.2）
        var isUnitTestHost = false
        /// DEBUG の起動引数 `-MiketaOpenFolder` で開くフォルダがある
        var hasLaunchArgumentFolders = false
        /// Dock や Finder から開く要求（`application(_:open:)`）を受けた。開けなかったときも含む
        var receivedOpenRequest = false
        /// ワークスペースのウィンドウがある（復元したか、開いている途中）
        var hasWorkspaceWindows = false
    }

    /// Dock のアイコンを押したとき（`applicationShouldHandleReopen`）の事実
    struct ReopenState: Equatable {
        var isUnitTestHost = false
        /// AppKit が渡す `hasVisibleWindows`。しまってあるウィンドウだけのときも true
        var hasVisibleWindows = false
        /// ワークスペースのウィンドウがある（隠れているものを含む）
        var hasWorkspaceWindows = false
    }

    /// 起動時に出すか。開くものが何もなかったときだけ出す。
    static func shouldShowAtLaunch(_ state: LaunchState) -> Bool {
        !state.isUnitTestHost
            && !state.hasLaunchArgumentFolders
            && !state.receivedOpenRequest
            && !state.hasWorkspaceWindows
    }

    /// Dock のアイコンを押したときに出すか。見えているウィンドウもワークスペースのウィンドウもないときだけ出す。
    /// 出さないときは AppKit に任せる（しまってあるウィンドウを戻す）。
    static func shouldShowOnReopen(_ state: ReopenState) -> Bool {
        !state.isUnitTestHost && !state.hasVisibleWindows && !state.hasWorkspaceWindows
    }
}

/// 起動時の出来事を待ち合わせ、ウェルカムウィンドウの判定を 1 回だけ呼ぶ（設計書 2.2）。
///
/// `applicationDidFinishLaunching` と `NSApplication.didFinishRestoringWindowsNotification` は、どちらが先にも
/// 来うる（復元の完了ハンドラが遅れると、通知は `applicationDidFinishLaunching` の後になる）。起動時の開く要求
/// （`application(_:open:)`）は、両方の後でも届きうるが、両方が来てからメインキューに予約した処理よりは前に届く（実機、macOS 27.2）。
/// そのため、両方が来たら次の周回に判定を予約する。
final class LaunchWelcomeGate {
    /// メインキューの次の周回に処理を予約する。テストでは手で進める
    typealias Scheduler = @MainActor (@escaping @MainActor () -> Void) -> Void

    /// 起動時の開く要求を受けたか
    private(set) var receivedOpenRequest = false
    /// 判定を呼んだか
    private(set) var hasEvaluated = false

    private var didFinishLaunching = false
    private var didFinishRestoringWindows = false
    private var isScheduled = false
    private let schedule: Scheduler
    private let evaluate: @MainActor (_ receivedOpenRequest: Bool) -> Void

    /// - Parameters:
    ///   - schedule: 処理を次の周回に予約する。既定はメインキュー
    ///   - evaluate: 判定する処理。起動時の開く要求を受けたかを渡す。1 回だけ呼ばれる
    init(
        schedule: @escaping Scheduler = LaunchWelcomeGate.scheduleOnMainQueue,
        evaluate: @escaping @MainActor (_ receivedOpenRequest: Bool) -> Void
    ) {
        self.schedule = schedule
        self.evaluate = evaluate
    }

    func noteDidFinishLaunching() {
        didFinishLaunching = true
        scheduleIfReady()
    }

    func noteDidFinishRestoringWindows() {
        didFinishRestoringWindows = true
        scheduleIfReady()
    }

    /// 開く要求を受けた。判定の後に届いたものは判定に影響しない（その時点ではもう判定済み）
    func noteOpenRequest() {
        receivedOpenRequest = true
    }

    private func scheduleIfReady() {
        guard didFinishLaunching, didFinishRestoringWindows, !isScheduled else { return }
        isScheduled = true
        schedule { [weak self] in
            guard let self, !hasEvaluated else { return }
            hasEvaluated = true
            evaluate(receivedOpenRequest)
        }
    }

    /// メインキューの次の周回に予約する（実機で順序を確かめた方法。設計書 2.2）
    static func scheduleOnMainQueue(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            work()
        }
    }
}
