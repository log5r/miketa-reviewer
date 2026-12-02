import AppKit
import LocalHost
import WorkspaceKit
import os

/// フォルダとワークスペースのウィンドウを 1 対 1 に保つ（WS-01、WS-02。設計書 2.2）。
///
/// 同じフォルダを開こうとしたら、新しいウィンドウを作らずに既存のウィンドウを前面に出す。
/// 同じフォルダかどうかは、シンボリックリンクを解決したうえで `fileResourceIdentifierKey` で比べる。
///
/// ウィンドウごとに状態の読み書き（`WorkspaceStateKeeper`）を作り、状態を読んでレイアウトを当ててから出す（WS-05）。
final class WorkspaceWindowManager {
    /// 管理しているウィンドウ（開いた順）
    private(set) var windowControllers: [WorkspaceWindowController] = []
    /// 状態の保存先（設計書 7.1、7.2）
    let stateStorage: StateStorage

    /// ウィンドウを前面に出す処理。テストでは画面に出さない処理に差し替える
    private let presentWindow: @MainActor (WorkspaceWindowController) -> Void
    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.workspace")
    /// 次のウィンドウの左上を置く位置
    private var cascadePoint = NSPoint.zero
    /// 閉じたウィンドウの、終わっていない状態の保存
    private var closingSaves: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(
        stateStorage: StateStorage,
        presentWindow: @escaping @MainActor (WorkspaceWindowController) -> Void = WorkspaceWindowManager.showWindow
    ) {
        self.stateStorage = stateStorage
        self.presentWindow = presentWindow
    }

    /// `url` のフォルダのウィンドウを返す。開いていなければ作る。どちらの場合もウィンドウを前面に出す。
    ///
    /// 新しいウィンドウは、状態を読んでレイアウトを当ててから出す。同じフォルダの判定とウィンドウの登録は
    /// 最初の待ちの前に済ませるので、読み込みの間に同じフォルダを開いても、ウィンドウは 1 つのまま。
    ///
    /// - Throws: `WorkspaceFolder.ResolutionError`（フォルダでない、存在しない、ファイル URL でない）
    @discardableResult
    func openWorkspace(at url: URL) async throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let controller = try windowController(forOpening: url)
        await controller.prepare()
        presentWindow(controller)
        return controller
    }

    /// AppKit の復元（`WorkspaceWindowRestoration`）から呼ぶ。状態を当てたウィンドウを返し、前面には出さない
    /// （AppKit が出す。しまってあったウィンドウは出さない）。
    func restoreWorkspace(at url: URL) async throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let controller = try windowController(forOpening: url)
        await controller.prepare()
        return controller
    }

    /// `url` のフォルダのウィンドウ。開いていなければ作って登録する（まだ出さない）
    private func windowController(forOpening url: URL) throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: url)
        if let existing = windowController(for: folder.identity) {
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
        let controller = WorkspaceWindowController(
            session: session,
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: stateStorage, workspaceID: folder.workspaceID)
        )
        controller.onClose = { [weak self] closed in
            self?.windowDidClose(closed)
        }
        position(controller.window)
        windowControllers.append(controller)
        // 監視を始めてからルートを読む
        session.start()
        logger.info("Opened workspace \(folder.url.path(percentEncoded: false), privacy: .private)")
        return controller
    }

    /// 管理から外し、始まった状態の保存を終わるまで持つ
    private func windowDidClose(_ controller: WorkspaceWindowController) {
        windowControllers.removeAll { $0 === controller }
        // 監視と読み込みを止める（設計 2.5）
        controller.session.close()
        let key = ObjectIdentifier(controller)
        let keeper = controller.stateKeeper
        closingSaves[key] = Task { [weak self] in
            await keeper.flush()
            self?.closingSaves[key] = nil
        }
    }

    /// 開いているウィンドウと閉じたばかりのウィンドウの状態をすべて書き、終わるまで待つ（終了時。設計書 2.2）
    func saveAllWorkspaceStates() async {
        let keepers = windowControllers.map(\.stateKeeper)
        keepers.forEach { $0.saveNow() }
        for keeper in keepers {
            await keeper.flush()
        }
        for save in Array(closingSaves.values) {
            await save.value
        }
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
    /// 再起動の復元では、この後に AppKit が記録した位置と大きさを当てる。フォルダごとには保存しない（設計書 2.2）。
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
