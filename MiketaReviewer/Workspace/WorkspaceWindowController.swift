import AppKit
import WorkspaceKit

/// 1 つのワークスペース（フォルダ）のウィンドウ（設計書 2.2）。
///
/// タイトルはフォルダ名で、プロキシアイコンを付ける（WS-03）。中身は仕様 3.1 の領域の分割
/// （`WorkspaceSplitViewController`）とツールバー（`WorkspaceToolbar`）で構成する。
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
    /// UI テストでワークスペースのウィンドウを探すための識別子（NFR-09）
    static let windowAccessibilityIdentifier = "workspace-window"

    let session: WorkspaceSession
    /// 開いたときのフォルダの同一性。フォルダの名前が変わっても同じ値のまま
    let folderIdentity: WorkspaceFolder.Identity
    /// ウィンドウが閉じるときに呼ばれる。`WorkspaceWindowManager` が管理から外すために使う
    var onClose: (@MainActor (WorkspaceWindowController) -> Void)?
    /// ナビゲータ、中央、インスペクタの分割。後続のタスクは各領域の中身をここから差し込む
    let splitViewController: WorkspaceSplitViewController
    /// ツールバーの delegate（`NSToolbar` は delegate を弱く参照するので、ここで保持する）
    let toolbar: WorkspaceToolbar

    /// 新しいウィンドウの中身の大きさ
    static let defaultContentSize = NSSize(width: 1100, height: 720)

    init(session: WorkspaceSession, folderIdentity: WorkspaceFolder.Identity) {
        self.session = session
        self.folderIdentity = folderIdentity
        splitViewController = WorkspaceSplitViewController(
            navigator: NavigatorViewController(navigators: NavigatorDescriptor.available(for: session)),
            editorArea: EditorAreaViewController(),
            // インスペクタ（エージェントの対話パネル）の中身はフェーズ 3 で作る。中身のない領域と切り替えは出さない
            inspector: nil
        )
        toolbar = WorkspaceToolbar(hasInspector: splitViewController.inspectorItem != nil)

        // サイドバーとインスペクタをタイトルバーの下まで広げるため、fullSizeContentView にする
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        // 管理側が参照を持つので、閉じたときに AppKit に解放させない
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier(Self.windowAccessibilityIdentifier)
        // 各領域の中身が後から増えても、フルキーボードアクセスの Tab の順序をビューの配置から作り直す
        window.autorecalculatesKeyViewLoop = true
        window.contentViewController = splitViewController
        // contentViewController を設定するとウィンドウがビューの大きさに合わせて変わるので、設定し直す
        window.setContentSize(Self.defaultContentSize)
        window.contentMinSize = NSSize(width: 480, height: 320)
        window.toolbarStyle = .unified
        window.toolbar = toolbar.toolbar
        super.init(window: window)
        window.delegate = self
        Self.applyTitle(of: session.rootURL, to: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// タイトルにフォルダの表示名を、`representedURL` にフォルダを設定する。
    /// `representedURL` によってプロキシアイコン（⌘クリックでパスのメニュー、ドラッグ）が付く（WS-03）。
    private static func applyTitle(of folder: URL, to window: NSWindow) {
        window.representedURL = folder
        window.title = FileManager.default.displayName(atPath: folder.path(percentEncoded: false))
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        onClose?(self)
    }
}
