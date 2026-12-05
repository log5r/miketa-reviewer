import AppKit

/// ワークスペースのウィンドウのツールバー（仕様 3.1、設計書 2.3、NFR-08）。
///
/// 項目は左から次の順に並べる。
/// 1. サイドバーの切り替え（標準の項目）と、サイドバーの区切り（`NSTrackingSeparatorToolbarItem`）
/// 2. 差分のレイアウトの切り替え（T42。差分ビューを見せている間だけ出す）
/// 3. 状態の表示（`statusItemIdentifiers`）。リモート操作の進捗、ブランチピッカー、フェッチ、プル、プッシュ（T48）、制限モードの表示（T05）。
///    エージェントの状態（T74）は Git の項目の後ろ、制限モードの表示の前
/// 4. インスペクタの区切りと切り替え（標準の項目）。インスペクタがあるときだけ
///
/// 標準の切り替えの項目は、target を nil にして `toggleSidebar(_:)`／`toggleInspector(_:)` を送る。
/// 表示メニューの項目と同じセレクタである（設計書 2.1）。
final class WorkspaceToolbar: NSObject, NSToolbarDelegate {
    static let identifier = NSToolbar.Identifier("WorkspaceToolbar")
    /// サイドバーの切り替えのボタンの識別子（NFR-09）
    static let toggleSidebarAccessibilityIdentifier = "toolbar-toggle-sidebar"
    /// インスペクタの切り替えのボタンの識別子（NFR-09）
    static let toggleInspectorAccessibilityIdentifier = "toolbar-toggle-inspector"
    /// 制限モードの表示（仕様 WS-07、設計書 2.2）
    static let restrictedModeItemIdentifier = NSToolbarItem.Identifier("restrictedMode")
    /// 制限モードの表示のボタンの識別子（NFR-09）
    static let restrictedModeAccessibilityIdentifier = "toolbar-restricted-mode"
    /// 差分のレイアウトの切り替え（仕様 3.1、設計書 8.2）
    static let diffLayoutItemIdentifier = NSToolbarItem.Identifier("diffLayout")

    let toolbar: NSToolbar
    /// インスペクタの切り替えと区切りを置くか
    let hasInspector: Bool

    /// 状態の表示の項目。可変スペースの後ろ（右寄せ）に並ぶ。状態によって出し隠しする項目は、並びから外さずに
    /// `NSToolbarItem.isHidden` で切り替える（設計書 2.3）
    let statusItemIdentifiers: [NSToolbarItem.Identifier] = WorkspaceToolbar.sourceControlItemIdentifiers
        + [WorkspaceToolbar.agentStatusItemIdentifier, WorkspaceToolbar.restrictedModeItemIdentifier]

    /// Git の項目に最後に当てた中身（T48。項目を後から作るときに使う）
    var sourceControlState: SourceControlToolbarState?
    /// エージェントの項目に最後に当てた状態（T74。項目を後から作るときに使う）
    var agentStatus: AgentToolbarStatus?
    /// ブランチピッカーのメニューの delegate（ウィンドウ。開くたびに中身を作り直す）。ピッカーができる前に設定してもよい
    weak var branchMenuDelegate: (any NSMenuDelegate)? {
        didSet { branchPopUp?.menu?.delegate = branchMenuDelegate }
    }

    /// ツールバーを作る。区切りが分割の位置に揃うよう、`NSToolbar` は分割ビューと同じウィンドウに付ける。
    /// `NSToolbar` は delegate を弱く参照するので、呼び出し側がこのオブジェクトを保持する。
    init(hasInspector: Bool) {
        self.hasInspector = hasInspector
        toolbar = NSToolbar(identifier: Self.identifier)
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        // カスタマイズを許すかは未決（計画 1 の G58。計画 2 の 8.4 の H6）。決まるまで切っておく
        toolbar.allowsUserCustomization = false
    }

    /// 並べる項目（左から）。
    var itemIdentifiers: [NSToolbarItem.Identifier] {
        var identifiers: [NSToolbarItem.Identifier] = [.toggleSidebar, .sidebarTrackingSeparator]
        let trailing = [Self.diffLayoutItemIdentifier] + statusItemIdentifiers + (hasInspector ? [.inspectorTrackingSeparator, .toggleInspector] : [])
        if !trailing.isEmpty {
            identifiers.append(.flexibleSpace)
            identifiers += trailing
        }
        return identifiers
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        itemIdentifiers
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        itemIdentifiers
    }

    /// 標準の項目（切り替え、区切り、可変スペース）は、nil を返すと AppKit が作る。
    /// 区切りは、ウィンドウの `contentViewController` の分割ビューを AppKit が見つけて、その区切り線に揃える（ユニットテストで確認）。
    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.restrictedModeItemIdentifier:
            Self.makeRestrictedModeItem()
        case Self.diffLayoutItemIdentifier:
            Self.makeDiffLayoutItem()
        case Self.agentStatusItemIdentifier:
            Self.makeAgentStatusItem()
        default:
            makeSourceControlItem(itemIdentifier)
        }
    }

    // MARK: - 差分のレイアウトの切り替え（仕様 3.1、DF-01）

    /// 差分のレイアウトの切り替えの項目。ツールバーにまだ入っていなければ nil
    var diffLayoutItem: NSToolbarItem? {
        toolbar.items.first { $0.itemIdentifier == Self.diffLayoutItemIdentifier }
    }

    /// 差分のレイアウトの切り替えを出すか隠す。中央に差分ビューを見せたとき・隠したときに呼ぶ（T43）
    func setDiffLayoutItemVisible(_ visible: Bool) {
        diffLayoutItem?.isHidden = !visible
    }

    /// 差分のレイアウトの切り替え。表示メニューの項目と同じセレクタを、target を nil にしてレスポンダチェーンへ送る。
    /// 画像の項目なので AppKit が自動で検証し、有効・無効とヘルプタグ（次に切り替える先）は差分ビューの `validateToolbarItem(_:)` が決める。
    /// 差分ビューを見せるまで隠しておく
    static func makeDiffLayoutItem() -> NSToolbarItem {
        let label = DiffPresentation.layoutToolbarLabel
        let item = NSToolbarItem(itemIdentifier: diffLayoutItemIdentifier)
        item.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: label)
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.isBordered = true
        item.target = nil
        item.action = #selector(DiffViewController.toggleDiffLayout(_:))
        item.isHidden = true
        return item
    }

    // MARK: - 制限モードの表示（仕様 WS-07）

    /// 制限モードの表示の項目。ツールバーにまだ入っていなければ nil
    var restrictedModeItem: NSToolbarItem? {
        toolbar.items.first { $0.itemIdentifier == Self.restrictedModeItemIdentifier }
    }

    /// 制限モードの表示を出すか隠す。ウィンドウの信頼の状態が変わるたびに呼ぶ
    func setRestrictedModeIndicatorVisible(_ visible: Bool) {
        restrictedModeItem?.isHidden = !visible
    }

    /// 制限モードの表示。盾の記号と「制限モード」の文字のボタンで、色だけに頼らない（NFR-09）。
    /// 押すと、ファイルメニューの「フォルダを信頼…」と同じセレクタをレスポンダチェーンへ送る（設計書 2.1）。
    /// 作った時点では隠しておき、ウィンドウが信頼の状態を読んでから出す（ちらつかせない）
    private static func makeRestrictedModeItem() -> NSToolbarItem {
        let title = String(localized: "Restricted Mode", comment: "Toolbar item shown while the folder is open in Restricted Mode")
        let help = String(
            localized: "This folder is open in Restricted Mode. MiketaReviewer doesn’t run Git, and you can’t start agent sessions. Click to trust the folder.",
            comment: "Tooltip of the Restricted Mode toolbar item"
        )
        let image = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil) ?? NSImage()
        let button = NSButton(title: title, image: image, target: nil, action: #selector(WorkspaceWindowController.trustWorkspace(_:)))
        button.bezelStyle = .toolbar
        button.imagePosition = .imageLeading
        button.toolTip = help
        button.setAccessibilityLabel(title)
        button.setAccessibilityHelp(help)
        button.setAccessibilityIdentifier(restrictedModeAccessibilityIdentifier)

        let item = NSToolbarItem(itemIdentifier: restrictedModeItemIdentifier)
        item.view = button
        item.label = title
        item.paletteLabel = title
        item.toolTip = help
        item.visibilityPriority = .high
        // ツールバーからあふれたときのメニューの項目も、同じセレクタを送る
        item.menuFormRepresentation = NSMenuItem(title: title, action: #selector(WorkspaceWindowController.trustWorkspace(_:)), keyEquivalent: "")
        item.isHidden = true
        return item
    }

    /// 標準の切り替えのボタンに識別子を付ける。ボタンに付けた識別子は、アクセシビリティの階層でツールバーの項目の
    /// 要素の識別子として出る（実機、macOS 27.2。画面に出していないウィンドウのインスペクタの切り替えで確認）。
    func toolbarWillAddItem(_ notification: Notification) {
        guard let item = notification.userInfo?["item"] as? NSToolbarItem else { return }
        switch item.itemIdentifier {
        case .toggleSidebar:
            item.view?.setAccessibilityIdentifier(Self.toggleSidebarAccessibilityIdentifier)
        case .toggleInspector:
            item.view?.setAccessibilityIdentifier(Self.toggleInspectorAccessibilityIdentifier)
        case Self.agentStatusItemIdentifier:
            Self.apply(agentStatus, to: item)
        default:
            // Git の項目は、ウィンドウが先に当てた中身で始める（T48）
            if let state = sourceControlState, Self.sourceControlItemIdentifiers.contains(item.itemIdentifier) {
                Self.apply(state, to: item)
            }
        }
    }
}
