import AgentClaudeCode
import AppKit
import LocalHost
import ProcessKit
import WorkspaceKit

/// アプリのライフサイクル（設計書 2.1、2.2）。
///
/// アプリ全体で共有する `AppServices` と、フォルダとウィンドウを対応させる `WorkspaceWindowManager` を持つ。
/// `@main` は付けない。エントリポイントは `AppMain`（付けると `NSApplicationMain` が使われ、nib のない
/// 本構成では delegate が設定されない。実機）。
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let configuration: AppLaunchConfiguration
    let services: AppServices
    let windowManager: WorkspaceWindowManager
    /// 状態の保存先（設計書 7.1、7.2）。信頼の記録（T05）も同じルートに置く
    let stateStorage: StateStorage
    private let errorPresenter = ErrorPresenter()
    /// ヘルプ > 謝辞 のウィンドウ。初めて開くときに作り、以後は使い回す
    private var acknowledgmentsWindowController: AcknowledgmentsWindowController?
    /// 設定ウィンドウ（T21）。初めて開くときに作り、以後は使い回す（ウィンドウは 1 つだけ）
    private(set) var settingsWindowController: SettingsWindowController?
    /// 外観の設定を `NSApp.appearance` に当てる（T21。設計書 2.2）
    let appearanceController: AppearanceController
    /// ファイル > 最近使った項目を開く の中身を作る（NSMenu は delegate を弱く参照するので、ここで保持する）
    private let recentFoldersMenuController: RecentFoldersMenuController
    /// ウェルカムウィンドウ（WS-04）。初めて出すときに作り、以後は使い回す
    private(set) var welcomeWindowController: WelcomeWindowController?
    /// 起動時にウェルカムウィンドウを出すかの判定を、起動時の出来事の後に 1 回だけ呼ぶ（設計書 2.2）
    private(set) lazy var launchWelcomeGate = LaunchWelcomeGate { [weak self] receivedOpenRequest in
        self?.evaluateWelcomeWindowAtLaunch(receivedOpenRequest: receivedOpenRequest)
    }
    /// 終了の流れ。段階は `makeTerminationFlow()` で組み立てる
    private(set) lazy var terminationFlow = makeTerminationFlow()
    /// 動いている終了の流れ
    private var terminationTask: Task<Void, Never>?
    /// エージェントのターンの終わりと権限要求の通知（T74。設計書 2.2）
    let attentionCenter: AgentAttentionCenter
    private let notificationPoster: any AgentNotificationPosting
    /// エージェントの CLI を起動する設定。エージェントを使わない起動では nil（設定の「エージェント」のペインも探さない）
    private let agentConfiguration: LocalAgentConfiguration?

    init(configuration: AppLaunchConfiguration) {
        self.configuration = configuration
        stateStorage = configuration.makeStateStorage()
        services = AppServices(
            userDefaults: configuration.makeUserDefaults(),
            shellEnvironment: configuration.makeShellEnvironment(),
            stateStorage: stateStorage,
            recentFolders: configuration.makeRecentFolderStore()
        )
        notificationPoster = configuration.makeNotificationPoster()
        let settings = services.settings
        attentionCenter = AgentAttentionCenter(poster: notificationPoster, isEnabled: { settings.notifiesAgentEvents })
        agentConfiguration = configuration.makeAgentConfiguration(shellEnvironment: services.shellEnvironment, settings: services.settings)
        windowManager = WorkspaceWindowManager(
            stateStorage: stateStorage,
            trustPolicy: configuration.trustPolicy(store: services.trustStore),
            settings: services.settings,
            fileCommands: configuration.makeFileCommandEnvironment(),
            trashDirectory: configuration.trashDirectory,
            git: configuration.makeGitConfiguration(shellEnvironment: services.shellEnvironment, settings: services.settings),
            agents: agentConfiguration,
            attention: attentionCenter
        )
        recentFoldersMenuController = RecentFoldersMenuController(store: services.recentFolders)
        appearanceController = AppearanceController(settings: services.settings)
        super.init()
        windowManager.onDidOpenWorkspace = { [weak self] controller in
            self?.workspaceDidOpen(controller)
        }
        // 通知を押したら、そのワークスペースのウィンドウを前に出す（T74）
        attentionCenter.onActivateWorkspace = { [weak self] workspaceID in
            guard let controller = self?.windowManager.windowController(forWorkspaceID: workspaceID) else { return }
            controller.showWindow(nil)
            NSApp.activate()
        }
        if let poster = notificationPoster as? UserNotificationPoster {
            poster.onOpen = { [weak self] workspaceID in
                self?.attentionCenter.didOpenNotification(workspaceID: workspaceID)
            }
        }
    }

    // MARK: - NSApplicationDelegate

    func applicationWillFinishLaunching(_ notification: Notification) {
        // ログインシェルからの環境の取得を、できるだけ早く始める。バックグラウンドで動き、起動は待たない（設計書 4.2）
        services.shellEnvironment.start()
        // 起動のきっかけになった通知の応答も受けるため、起動を終える前に通知センターの delegate になる（T74）
        (notificationPoster as? UserNotificationPoster)?.install()
        // 最初のウィンドウ（復元、ウェルカム）を出す前に外観を当てる
        appearanceController.start()
        let mainMenu = MainMenuBuilder().install(in: NSApplication.shared)
        mainMenu.openRecentMenu.delegate = recentFoldersMenuController
        // 復元の完了ハンドラが遅れると、この通知は applicationDidFinishLaunching の後に来る（設計書 2.2）
        NotificationCenter.default.addObserver(
            self, selector: #selector(didFinishRestoringWindows(_:)),
            name: NSApplication.didFinishRestoringWindowsNotification, object: nil
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        openFolders(configuration.foldersToOpenAtLaunch)
        launchWelcomeGate.noteDidFinishLaunching()
    }

    @objc private func didFinishRestoringWindows(_ notification: Notification) {
        launchWelcomeGate.noteDidFinishRestoringWindows()
    }

    /// Dock アイコンへのドロップ、Finder や Dock のメニューの最近使った項目から開く要求（WS-01）。
    /// Info.plist の `CFBundleDocumentTypes` でフォルダ（`public.folder`）だけを受け付けると宣言している。
    func application(_ application: NSApplication, open urls: [URL]) {
        launchWelcomeGate.noteOpenRequest()
        openFolders(urls)
    }

    /// ワークスペースには「無題」の状態がないので、AppKit に無題の書類を作らせない。
    /// 開くものがないときは、代わりにウェルカムウィンドウを出す（`applicationShouldHandleReopen`、起動時の判定）。
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        false
    }

    /// ウィンドウがないときに Dock のアイコンを押したら、ウェルカムウィンドウを出す（WS-04。設計書 2.2）。
    /// それ以外は AppKit に任せる（しまってあるウィンドウを戻す）。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        let state = WelcomeWindowPolicy.ReopenState(
            isUnitTestHost: configuration.isUnitTestHost,
            hasVisibleWindows: hasVisibleWindows,
            hasWorkspaceWindows: !windowManager.windowControllers.isEmpty
        )
        guard WelcomeWindowPolicy.shouldShowOnReopen(state) else { return true }
        showWelcomeWindow(nil)
        return false
    }

    /// ウィンドウの復元（NFR-08）の記録は、安全な復号だけで読む（設計書 2.2）。
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /// 前面になった。エージェントの通知のバッジを消す（T74）
    func applicationDidBecomeActive(_ notification: Notification) {
        attentionCenter.appDidBecomeActive()
    }

    /// 別のアプリへ移った。すべてのワークスペースの未保存の文書を自動保存する（T13、ED-08。設計書 2.2）
    func applicationDidResignActive(_ notification: Notification) {
        windowManager.autosaveAllWindows()
    }

    /// 終了の前に、`TerminationFlow` の段階（状態の保存など）を済ませる（設計書 2.2）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 流れの最中にもう一度求められたら、二重に始めない。答えは動いている流れが返す
        guard terminationTask == nil else { return .terminateCancel }
        windowManager.beginTerminationReview()
        terminationTask = Task { [terminationFlow] in
            let shouldTerminate = await terminationFlow.run()
            // 最後の確かめ（run の中）からここまで await を挟まない（実行ループに戻らず、編集が入る隙間を作らない）
            terminationTask = nil
            if !shouldTerminate {
                windowManager.endTerminationReview()
            }
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        return .terminateLater
    }

    // MARK: - コマンド

    /// ファイル > 開く…（WS-01）。フォルダだけを選べるパネルを出す。
    @objc func openFolder(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.begin { [weak self, panel] response in
            guard response == .OK else { return }
            self?.openFolders(panel.urls)
        }
    }

    /// ファイル > 最近使った項目を開く の項目（WS-01）。項目の `representedObject` がフォルダの URL
    @objc func openRecentFolder(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        openFolders([url])
    }

    /// ファイル > 最近使った項目を開く > メニューを消去
    @objc func clearRecentFolders(_ sender: Any?) {
        services.recentFolders.clear()
        welcomeWindowController?.model.reload()
    }

    /// ウィンドウ > MiketaReviewer へようこそ（WS-04）。ウェルカムウィンドウを前面に出す
    @objc func showWelcomeWindow(_ sender: Any?) {
        let controller = welcomeWindowController ?? makeWelcomeWindowController()
        welcomeWindowController = controller
        controller.present()
    }

    /// ファイル > タブを閉じる／ウインドウを閉じる（⌘W。仕様 ED-01、設計書 2.3）。キーウィンドウがワークスペースの
    /// ウィンドウで選択中のタブがあればそのタブを閉じ、なければキーウィンドウを閉じる（`performClose(_:)` と同じ）
    @objc func closeTabOrWindow(_ sender: Any?) {
        switch CloseCommandTarget(keyWindow: NSApp.keyWindow) {
        case .tab(let controller):
            controller.closeSelectedEditorTab()
        case .window(let window):
            window.performClose(sender)
        case .none:
            NSSound.beep()
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(clearRecentFolders(_:)):
            return !services.recentFolders.folderURLs.isEmpty
        case #selector(closeTabOrWindow(_:)):
            let closeWindowItem = menuItem.menu?.items.first { $0.action == #selector(NSWindow.performClose(_:)) }
            return CloseCommandTarget(keyWindow: NSApp.keyWindow)
                .apply(toCloseTabOrWindowItem: menuItem, closeWindowItem: closeWindowItem)
        default:
            return true
        }
    }

    /// アプリケーションメニュー > 設定…（⌘,。SET-01、設計書 2.3）。設定ウィンドウを前面に出す。
    /// 開いていれば同じウィンドウを前に出す
    @objc func showSettingsWindow(_ sender: Any?) {
        preparedSettingsWindowController().present()
    }

    /// 設定ウィンドウのコントローラ。初めてなら作り、以後は同じものを返す（前面には出さない）
    func preparedSettingsWindowController() -> SettingsWindowController {
        let controller = settingsWindowController
            ?? SettingsWindowController(
                settings: services.settings,
                userDefaults: services.userDefaults,
                gitStatus: GitExecutableStatus(
                    settings: services.settings,
                    locate: GitExecutableStatus.live(shellEnvironment: services.shellEnvironment)
                ),
                agentStatus: makeAgentExecutableStatus()
            )
        if settingsWindowController == nil {
            let gitStatus = controller.gitStatus
            // 再取得で PATH が変わると見つかる CLI と git が変わるので、「Git」のペインと開いている対話パネルも探し直す
            controller.agentStatus.onEnvironmentReloaded = { [weak self] in
                gitStatus.refresh()
                self?.windowManager.redetectAgents()
            }
        }
        settingsWindowController = controller
        return controller
    }

    /// 「エージェント」のペインの `claude` とシェル環境（T75）。エージェントを使わない起動では探さない
    private func makeAgentExecutableStatus() -> AgentExecutableStatus {
        let detect: AgentExecutableStatus.Detect? = agentConfiguration.map { configuration in
            let provider = ClaudeCodeProvider.local(configuration)
            return { await provider.detect() }
        }
        return AgentExecutableStatus(settings: services.settings, detect: detect, shellEnvironment: services.shellEnvironment)
    }

    /// ヘルプ > 謝辞（NFR-18）。第三者のライセンス表記のウィンドウを前面に出す。
    @objc func showAcknowledgments(_ sender: Any?) {
        do {
            let controller = try acknowledgmentsWindowController
                ?? AcknowledgmentsWindowController(notices: ThirdPartyNotices.load())
            acknowledgmentsWindowController = controller
            controller.showWindow(sender)
        } catch {
            errorPresenter.present(error)
        }
    }

    // MARK: - フォルダを開く

    /// `urls` のフォルダを、渡された順にそれぞれのウィンドウで開く。開けなかったものはアラートで知らせる。
    /// どの入口（⌘O、ドロップ、最近使った項目、ウェルカムウィンドウ、起動引数）も `openWorkspace(at:)` を通す。
    /// `.git` のないフォルダも同じように開き、警告を出さない（WS-06）。
    private func openFolders(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            for url in urls {
                do {
                    try await windowManager.openWorkspace(at: url)
                } catch {
                    errorPresenter.present(error)
                    // 消えた最近のフォルダを選んだときなど。一覧を作り直して、存在しないものを外す
                    welcomeWindowController?.model.reload()
                }
            }
        }
    }

    /// フォルダを開いた（`openWorkspace(at:)`）。最近のフォルダに記録し、ウェルカムウィンドウを閉じる（設計書 2.2）
    private func workspaceDidOpen(_ controller: WorkspaceWindowController) {
        services.recentFolders.noteFolder(controller.session.rootURL)
        welcomeWindowController?.close()
    }

    // MARK: - ウェルカムウィンドウ（WS-04）

    /// 起動時の出来事がそろった後に、`LaunchWelcomeGate` から 1 回だけ呼ばれる
    private func evaluateWelcomeWindowAtLaunch(receivedOpenRequest: Bool) {
        let state = WelcomeWindowPolicy.LaunchState(
            isUnitTestHost: configuration.isUnitTestHost,
            hasLaunchArgumentFolders: configuration.hasFoldersToOpenAtLaunch,
            receivedOpenRequest: receivedOpenRequest,
            hasWorkspaceWindows: !windowManager.windowControllers.isEmpty
        )
        if WelcomeWindowPolicy.shouldShowAtLaunch(state) {
            showWelcomeWindow(nil)
        }
    }

    private func makeWelcomeWindowController() -> WelcomeWindowController {
        let model = WelcomeModel(
            store: services.recentFolders,
            openFolders: { [weak self] urls in self?.openFolders(urls) },
            showOpenPanel: { [weak self] in self?.openFolder(nil) }
        )
        return WelcomeWindowController(model: model)
    }

    // MARK: - 終了

    /// 終了の流れの段階。未保存の確認（T12）、エージェントの終了（T76）、状態の保存の順。
    /// 終了を許す直前に、確かめていない未保存の変更がないかをもう一度見る（あれば確認からやり直す）
    private func makeTerminationFlow() -> TerminationFlow {
        TerminationFlow(
            steps: [
                TerminationFlow.reviewUnsavedChangesStep { [windowManager] in
                    await windowManager.reviewUnsavedChangesBeforeTermination()
                },
                TerminationFlow.stopAgentsStep { [windowManager] in
                    await windowManager.confirmStoppingAgentsBeforeTermination()
                } stop: { [windowManager] in
                    await windowManager.stopAllAgentSessions()
                },
                TerminationFlow.savingStep { [windowManager] in
                    await windowManager.saveAllWorkspaceStates()
                },
            ],
            isReadyToTerminate: { [windowManager] in
                !windowManager.hasUnreviewedChangesBeforeTermination
            }
        )
    }
}

/// ⌘W（`AppDelegate.closeTabOrWindow(_:)`）の対象（設計書 2.3）。キーウィンドウだけを見る
/// （クイックルックのパネルがキーのときに、メインウィンドウのタブを閉じない）
enum CloseCommandTarget {
    /// ワークスペースのウィンドウの選択中のタブ
    case tab(WorkspaceWindowController)
    /// キーウィンドウ（タブのないワークスペースのウィンドウ、ウェルカムなどほかのウィンドウ）
    case window(NSWindow)
    /// キーウィンドウがない
    case none

    init(keyWindow: NSWindow?) {
        guard let keyWindow else {
            self = .none
            return
        }
        if let controller = keyWindow.windowController as? WorkspaceWindowController,
           controller.session.documents.selected != nil {
            self = .tab(controller)
        } else {
            self = .window(keyWindow)
        }
    }

    /// 項目名。タブを閉じるなら「タブを閉じる」、それ以外は「ウインドウを閉じる」（Xcode と Safari の慣習）
    var menuItemTitle: String {
        switch self {
        case .tab: CloseCommandTitles.closeTab
        case .window, .none: CloseCommandTitles.closeWindow
        }
    }

    /// ⌘W の項目の名前を当て、⌘W が「ウインドウを閉じる」と読める間は ⇧⌘W の項目（同じ名前）を隠す（設計書 2.3）。
    /// ⇧⌘W の項目は `allowsKeyEquivalentWhenHidden` なので、隠れていてもキーは効く。⌘W の項目が有効かを返す
    func apply(toCloseTabOrWindowItem item: NSMenuItem, closeWindowItem: NSMenuItem?) -> Bool {
        item.title = menuItemTitle
        closeWindowItem?.isHidden = hidesCloseWindowItem
        return isEnabled
    }

    /// ⇧⌘W の項目を隠すか（⌘W の項目が「ウインドウを閉じる」と読める）
    var hidesCloseWindowItem: Bool {
        if case .tab = self { false } else { true }
    }

    /// 有効か。ウィンドウは閉じるボタンを持つ（閉じられる）ときだけ。閉じる確認の最中のタブは閉じない
    var isEnabled: Bool {
        switch self {
        case .tab(let controller): !controller.isReviewingUnsavedChanges
        case .window(let window): window.styleMask.contains(.closable)
        case .none: false
        }
    }
}

/// 閉じるコマンドの項目名（メニューとテストで共有する）
enum CloseCommandTitles {
    static var closeTab: String {
        String(localized: "Close Tab", comment: "File menu item (Command-W) that closes the selected editor tab")
    }

    static var closeWindow: String {
        String(localized: "Close Window", comment: "File menu item that closes the window. Command-W uses it when the window has no tabs")
    }
}
