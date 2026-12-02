import AppKit
import ProcessKit
import WorkspaceKit

/// アプリのライフサイクル（設計書 2.1、2.2）。
///
/// アプリ全体で共有する `AppServices` と、フォルダとウィンドウを対応させる `WorkspaceWindowManager` を持つ。
/// `@main` は付けない。エントリポイントは `AppMain`（付けると `NSApplicationMain` が使われ、nib のない
/// 本構成では delegate が設定されない。実機）。
final class AppDelegate: NSObject, NSApplicationDelegate {
    let configuration: AppLaunchConfiguration
    let services: AppServices
    let windowManager: WorkspaceWindowManager
    /// 状態の保存先（設計書 7.1、7.2）。信頼の記録（T05）も同じルートに置く
    let stateStorage: StateStorage
    private let errorPresenter = ErrorPresenter()
    /// ヘルプ > 謝辞 のウィンドウ。初めて開くときに作り、以後は使い回す
    private var acknowledgmentsWindowController: AcknowledgmentsWindowController?
    /// 終了の流れ。段階は `makeTerminationFlow()` で組み立てる
    private(set) lazy var terminationFlow = makeTerminationFlow()
    /// 動いている終了の流れ
    private var terminationTask: Task<Void, Never>?

    init(configuration: AppLaunchConfiguration) {
        self.configuration = configuration
        stateStorage = configuration.makeStateStorage()
        services = AppServices(
            userDefaults: configuration.makeUserDefaults(),
            shellEnvironment: configuration.makeShellEnvironment(),
            stateStorage: stateStorage
        )
        windowManager = WorkspaceWindowManager(
            stateStorage: stateStorage,
            trustPolicy: configuration.trustPolicy(store: services.trustStore)
        )
        super.init()
    }

    // MARK: - NSApplicationDelegate

    func applicationWillFinishLaunching(_ notification: Notification) {
        // ログインシェルからの環境の取得を、できるだけ早く始める。バックグラウンドで動き、起動は待たない（設計書 4.2）
        services.shellEnvironment.start()
        MainMenuBuilder().install(in: NSApplication.shared)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        openFolders(configuration.foldersToOpenAtLaunch)
    }

    /// Dock アイコンへのドロップや Finder から開く要求（WS-01）。Info.plist の `CFBundleDocumentTypes` で
    /// フォルダ（`public.folder`）だけを受け付けると宣言している。
    func application(_ application: NSApplication, open urls: [URL]) {
        openFolders(urls)
    }

    /// ワークスペースには「無題」の状態がないので、AppKit に無題の書類を作らせない。
    /// 開くものがないときに何を出すか（ウェルカムウィンドウ）は T04 で決める。
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        false
    }

    /// ウィンドウの復元（NFR-08）の記録は、安全な復号だけで読む（設計書 2.2）。
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /// 終了の前に、`TerminationFlow` の段階（状態の保存など）を済ませる（設計書 2.2）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 流れの最中にもう一度求められたら、二重に始めない。答えは動いている流れが返す
        guard terminationTask == nil else { return .terminateCancel }
        terminationTask = Task { [terminationFlow] in
            let shouldTerminate = await terminationFlow.run()
            terminationTask = nil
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
    private func openFolders(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            for url in urls {
                do {
                    try await windowManager.openWorkspace(at: url)
                } catch {
                    errorPresenter.present(error)
                }
            }
        }
    }

    // MARK: - 終了

    /// 終了の流れの段階。未保存の確認（T12）とエージェントの終了（フェーズ 3）は、状態の保存より前に足す
    private func makeTerminationFlow() -> TerminationFlow {
        TerminationFlow(steps: [
            TerminationFlow.savingStep { [windowManager] in
                await windowManager.saveAllWorkspaceStates()
            },
        ])
    }
}
