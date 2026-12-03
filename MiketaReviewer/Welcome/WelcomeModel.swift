import Foundation
import Observation

/// ウェルカムウィンドウの状態と操作（WS-01、WS-04）。
///
/// 開く操作は `AppDelegate` に渡す（フォルダを開く入口は `WorkspaceWindowManager.openWorkspace(at:)` 1 つ）。
@Observable
final class WelcomeModel {
    /// 表示する最近のフォルダ（新しい順。存在しないものは除いてある）
    private(set) var recentFolders: [RecentFolderItem] = []
    /// 選んでいる最近のフォルダ
    var selection: RecentFolderItem.ID?
    /// フォルダをウィンドウの上にドラッグしている
    var isDropTargeted = false

    @ObservationIgnored private let store: any RecentFolderStore
    @ObservationIgnored private let openFolders: @MainActor ([URL]) -> Void
    @ObservationIgnored private let showOpenPanel: @MainActor () -> Void

    /// - Parameters:
    ///   - store: 最近のフォルダの一覧
    ///   - openFolders: フォルダを開く（最近のフォルダ、ドロップ）
    ///   - showOpenPanel: 「フォルダを開く…」のパネルを出す（ファイル > 開く… と同じ）
    init(
        store: any RecentFolderStore,
        openFolders: @escaping @MainActor ([URL]) -> Void,
        showOpenPanel: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.openFolders = openFolders
        self.showOpenPanel = showOpenPanel
        reload()
    }

    /// 一覧を読み直す。選んでいたフォルダが残っていればそのまま、なければ先頭を選ぶ
    func reload() {
        recentFolders = RecentFolderItem.items(from: store.folderURLs)
        if selection == nil || !recentFolders.contains(where: { $0.id == selection }) {
            selection = recentFolders.first?.id
        }
    }

    /// `id` の最近のフォルダを開く（ダブルクリック、Return）
    func openRecentFolder(id: RecentFolderItem.ID) {
        guard let item = recentFolders.first(where: { $0.id == id }) else { return }
        openFolders([item.url])
    }

    /// 選んでいる最近のフォルダを開く
    func openSelectedFolder() {
        guard let selection else { return }
        openRecentFolder(id: selection)
    }

    /// ドロップされたフォルダを開く
    func openDroppedFolders(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        openFolders(urls)
    }

    /// 「フォルダを開く…」
    func chooseFolder() {
        showOpenPanel()
    }
}
