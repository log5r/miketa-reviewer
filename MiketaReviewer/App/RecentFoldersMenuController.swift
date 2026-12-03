import AppKit

/// ファイル > 最近使った項目を開く のサブメニューを、開くたびに `RecentFolderStore` から作り直す（WS-01。設計書 2.2）。
///
/// コードで組み立てたメニューには AppKit が最近使った項目を入れない（nib の特別なメニューの指定に当たる公開 API がない。
/// 実機、macOS 27.2）ので、自前で作る。一覧そのものは `NSDocumentController` に置くので、Dock のメニューにも出る。
///
/// 項目は target を nil にしてレスポンダチェーンへ送る。受け手は `AppDelegate`（`openRecentFolder(_:)`、
/// `clearRecentFolders(_:)`）。
final class RecentFoldersMenuController: NSObject, NSMenuDelegate {
    /// 項目のアイコンの大きさ（標準のメニューの小さいアイコン）
    static let iconSize: CGFloat = 16

    private let store: any RecentFolderStore

    init(store: any RecentFolderStore) {
        self.store = store
    }

    /// 「メニューを消去」の名前
    static var clearMenuTitle: String {
        String(localized: "Clear Menu", comment: "Last item of File > Open Recent that clears the list")
    }

    /// 項目のない状態のサブメニューの中身（組み立てたときの初期値）
    static func populateEmpty(_ menu: NSMenu) {
        populate(menu, with: [])
    }

    /// `menu` の中身を `items` の項目と「メニューを消去」にする。
    static func populate(_ menu: NSMenu, with items: [RecentFolderItem]) {
        menu.removeAllItems()
        for item in items {
            let menuItem = NSMenuItem(
                title: item.menuTitle,
                action: #selector(AppDelegate.openRecentFolder(_:)),
                keyEquivalent: ""
            )
            menuItem.representedObject = item.url
            menuItem.image = item.icon(size: iconSize)
            menuItem.toolTip = item.abbreviatedPath
            menu.addItem(menuItem)
        }
        if !items.isEmpty {
            menu.addItem(.separator())
        }
        menu.addItem(NSMenuItem(
            title: clearMenuTitle,
            action: #selector(AppDelegate.clearRecentFolders(_:)),
            keyEquivalent: ""
        ))
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        Self.populate(menu, with: RecentFolderItem.items(from: store.folderURLs))
    }

    /// ショートカットを持つ項目はないので、キーを押すたびに一覧を作り直させない
    func menuHasKeyEquivalent(
        _ menu: NSMenu,
        for event: NSEvent,
        target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
        action: UnsafeMutablePointer<Selector?>
    ) -> Bool {
        false
    }
}
