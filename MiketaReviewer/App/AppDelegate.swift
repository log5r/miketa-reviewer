import AppKit

/// アプリのライフサイクル（設計書 2.1、2.2）。
///
/// アプリ全体で共有する `AppServices` と、フォルダとウィンドウを対応させる `WorkspaceWindowManager` を持つ。
/// `@main` は付けない。エントリポイントは `AppMain`（付けると `NSApplicationMain` が使われ、nib のない
/// 本構成では delegate が設定されない。実機）。
final class AppDelegate: NSObject, NSApplicationDelegate {
    let configuration: AppLaunchConfiguration
    let services: AppServices
    let windowManager: WorkspaceWindowManager
    private let errorPresenter = ErrorPresenter()
    /// ヘルプ > 謝辞 のウィンドウ。初めて開くときに作り、以後は使い回す
    private var acknowledgmentsWindowController: AcknowledgmentsWindowController?

    init(configuration: AppLaunchConfiguration) {
        self.configuration = configuration
        services = AppServices(userDefaults: configuration.makeUserDefaults())
        windowManager = WorkspaceWindowManager()
        super.init()
    }

    // MARK: - NSApplicationDelegate

    func applicationWillFinishLaunching(_ notification: Notification) {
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

    /// `urls` のフォルダをそれぞれのウィンドウで開く。開けなかったものはアラートで知らせる。
    private func openFolders(_ urls: [URL]) {
        for url in urls {
            do {
                try windowManager.openWorkspace(at: url)
            } catch {
                errorPresenter.present(error)
            }
        }
    }
}
