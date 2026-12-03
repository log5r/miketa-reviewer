import AppKit
import WorkspaceKit

/// 1 つのワークスペース（フォルダ）のウィンドウ（設計書 2.2）。
///
/// タイトルはフォルダ名で、プロキシアイコンを付ける（WS-03）。ウィンドウの中身（分割ビューとツールバー）は T02 で入れる。
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
    /// UI テストでワークスペースのウィンドウを探すための識別子（NFR-09）
    static let windowAccessibilityIdentifier = "workspace-window"

    let session: WorkspaceSession
    /// 開いたときのフォルダの同一性。フォルダの名前が変わっても同じ値のまま
    let folderIdentity: WorkspaceFolder.Identity
    /// ウィンドウが閉じるときに呼ばれる。`WorkspaceWindowManager` が管理から外すために使う
    var onClose: (@MainActor (WorkspaceWindowController) -> Void)?

    init(session: WorkspaceSession, folderIdentity: WorkspaceFolder.Identity) {
        self.session = session
        self.folderIdentity = folderIdentity
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        // 管理側が参照を持つので、閉じたときに AppKit に解放させない
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 480, height: 320)
        window.setAccessibilityIdentifier(Self.windowAccessibilityIdentifier)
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
