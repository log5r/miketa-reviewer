import AppKit

/// ワークスペースのウィンドウの領域の分割（仕様 3.1、設計書 2.3）。
///
/// 左から、ナビゲータ（標準のサイドバーの分割項目）、中央の領域、インスペクタ（標準のインスペクタの分割項目）の順に並べる。
/// 表示と非表示の切り替えは、`NSSplitViewController` の標準のアクション `toggleSidebar(_:)` と `toggleInspector(_:)` に任せる。
/// メニューとツールバーの項目はどちらも target を nil にしてこれらのセレクタを送る（設計書 2.1）。
/// 有効・無効と項目の名前（表示／非表示）は、`NSSplitViewController` の標準の検証が決める。
/// ウィンドウの最初の応答者がウィンドウ自身のときも届く。`NSWindow` が `supplementalTarget(forAction:sender:)` で
/// `contentViewController` を返すためである（実機、macOS 27.2。`tryToPerform(_:with:)` はこれを見ないので、
/// テストでは `NSApplication.target(forAction:to:from:)` と同じ順にたどる）。
final class WorkspaceSplitViewController: NSSplitViewController {
    /// UI テストで分割ビューを探すための識別子（NFR-09）
    static let splitViewAccessibilityIdentifier = "workspace-split-view"
    /// 中央の領域の最小の幅。ウィンドウをこれより狭めると、サイドバーが自動で折りたたまれる
    static let editorAreaMinimumThickness: CGFloat = 320

    let navigatorViewController: NavigatorViewController
    let editorAreaViewController: EditorAreaViewController
    /// インスペクタの中身。インスペクタを持たないときは nil
    let inspectorViewController: NSViewController?

    let navigatorItem: NSSplitViewItem
    let editorAreaItem: NSSplitViewItem
    /// インスペクタの分割項目。インスペクタを持たないときは nil
    let inspectorItem: NSSplitViewItem?

    /// - Parameter inspector: インスペクタの中身。nil ならインスペクタの分割項目を作らない
    init(navigator: NavigatorViewController, editorArea: EditorAreaViewController, inspector: NSViewController? = nil) {
        navigatorViewController = navigator
        editorAreaViewController = editorArea
        inspectorViewController = inspector
        navigatorItem = NSSplitViewItem(sidebarWithViewController: navigator)
        editorAreaItem = NSSplitViewItem(viewController: editorArea)
        editorAreaItem.minimumThickness = Self.editorAreaMinimumThickness
        inspectorItem = inspector.map { NSSplitViewItem(inspectorWithViewController: $0) }
        super.init(nibName: nil, bundle: nil)
        addSplitViewItem(navigatorItem)
        addSplitViewItem(editorAreaItem)
        if let inspectorItem {
            addSplitViewItem(inspectorItem)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.setAccessibilityIdentifier(Self.splitViewAccessibilityIdentifier)
    }
}
