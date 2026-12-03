import AppKit
import LocalHost
import WorkspaceKit
import os

/// フォルダとワークスペースのウィンドウを 1 対 1 に保つ（WS-01、WS-02。設計書 2.2）。
///
/// 同じフォルダを開こうとしたら、新しいウィンドウを作らずに既存のウィンドウを前面に出す。
/// 同じフォルダかどうかは、シンボリックリンクを解決したうえで `fileResourceIdentifierKey` で比べる。
final class WorkspaceWindowManager {
    /// 管理しているウィンドウ（開いた順）
    private(set) var windowControllers: [WorkspaceWindowController] = []

    /// ウィンドウを前面に出す処理。テストでは画面に出さない処理に差し替える
    private let presentWindow: @MainActor (WorkspaceWindowController) -> Void
    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.workspace")
    /// 次のウィンドウの左上を置く位置
    private var cascadePoint = NSPoint.zero

    init(presentWindow: @escaping @MainActor (WorkspaceWindowController) -> Void = WorkspaceWindowManager.showWindow) {
        self.presentWindow = presentWindow
    }

    /// `url` のフォルダのウィンドウを返す。開いていなければ作る。どちらの場合もウィンドウを前面に出す。
    ///
    /// - Throws: `WorkspaceFolder.ResolutionError`（フォルダでない、存在しない、ファイル URL でない）
    @discardableResult
    func openWorkspace(at url: URL) throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: url)
        if let existing = windowController(for: folder.identity) {
            presentWindow(existing)
            return existing
        }
        let host: LocalWorkspaceHost
        do {
            host = try LocalWorkspaceHost(folder: folder.url)
        } catch {
            // 解決した直後に消えたか、アクセスできなくなった
            throw .unreachable(url)
        }
        let session = WorkspaceSession(rootURL: folder.url, host: host)
        let controller = WorkspaceWindowController(session: session, folderIdentity: folder.identity)
        controller.onClose = { [weak self] closed in
            self?.windowControllers.removeAll { $0 === closed }
            // 監視と読み込みを止める（設計 2.5）
            closed.session.close()
        }
        position(controller.window)
        windowControllers.append(controller)
        // 監視を始めてからルートを読む
        session.start()
        logger.info("Opened workspace \(folder.url.path(percentEncoded: false), privacy: .private)")
        presentWindow(controller)
        return controller
    }

    /// `identity` のフォルダを開いているウィンドウ。
    func windowController(for identity: WorkspaceFolder.Identity) -> WorkspaceWindowController? {
        windowControllers.first { $0.folderIdentity == identity }
    }

    /// 既定の前面への出し方。しまってあるウィンドウも元に戻す。
    static func showWindow(_ controller: WorkspaceWindowController) {
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// 最初のウィンドウは画面の中央に、2 つ目以降は前のウィンドウから少しずつずらして置く。
    /// ウィンドウの位置と大きさの復元は T03 で入れる。
    private func position(_ window: NSWindow?) {
        guard let window else { return }
        if windowControllers.isEmpty {
            window.center()
            // 原点を渡すとウィンドウは動かず、次のウィンドウを置く位置だけが返る
            cascadePoint = window.cascadeTopLeft(from: .zero)
        } else {
            cascadePoint = window.cascadeTopLeft(from: cascadePoint)
        }
    }
}
