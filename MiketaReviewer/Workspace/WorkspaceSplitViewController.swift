import AppKit
import WorkspaceKit

/// ワークスペースのウィンドウの領域の分割（仕様 3.1、設計書 2.3）。
///
/// 左から、ナビゲータ（標準のサイドバーの分割項目）、中央の領域、インスペクタ（標準のインスペクタの分割項目）の順に並べる。
/// 中央の領域の上端には、進行中の操作のバナーを付属として置く（T49）。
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
    /// インスペクタの幅の範囲（T64）。標準のインスペクタの分割項目は幅が 270 に固定されるので、会話を読みやすい幅まで広げられるようにする
    static let inspectorMinimumThickness: CGFloat = 240
    static let inspectorMaximumThickness: CGFloat = 640

    let navigatorViewController: NavigatorViewController
    let editorAreaViewController: EditorAreaViewController
    /// インスペクタの中身。インスペクタを持たないときは nil
    let inspectorViewController: NSViewController?

    let navigatorItem: NSSplitViewItem
    let editorAreaItem: NSSplitViewItem
    /// インスペクタの分割項目。インスペクタを持たないときは nil
    let inspectorItem: NSSplitViewItem?
    /// 進行中の操作のバナー（T49）。中央の領域の上端の付属。操作がなければ畳む
    let operationBanner = OperationBannerViewController()

    /// - Parameter inspector: インスペクタの中身。nil ならインスペクタの分割項目を作らない
    init(navigator: NavigatorViewController, editorArea: EditorAreaViewController, inspector: NSViewController? = nil) {
        navigatorViewController = navigator
        editorAreaViewController = editorArea
        inspectorViewController = inspector
        navigatorItem = NSSplitViewItem(sidebarWithViewController: navigator)
        editorAreaItem = NSSplitViewItem(viewController: editorArea)
        editorAreaItem.minimumThickness = Self.editorAreaMinimumThickness
        editorAreaItem.addTopAlignedAccessoryViewController(operationBanner)
        inspectorItem = inspector.map { content in
            let item = NSSplitViewItem(inspectorWithViewController: content)
            item.minimumThickness = Self.inspectorMinimumThickness
            item.maximumThickness = Self.inspectorMaximumThickness
            return item
        }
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
        // 分割の幅と開閉の変化を知る。ビューの通知で、モデルの変更通知ではない（設計書 2.2、2.4）。
        // NSSplitViewController は分割の delegate なので、delegate のメソッドを上書きせずに通知で受ける
        NotificationCenter.default.addObserver(
            self, selector: #selector(splitViewSubviewsDidResize(_:)),
            name: NSSplitView.didResizeSubviewsNotification, object: splitView
        )
        navigatorViewController.onSelectedNavigatorChange = { [weak self] in
            self?.onLayoutChange?()
        }
    }

    // MARK: - レイアウトの保存と復元（WS-05、設計書 2.2）

    /// レイアウト（分割の幅、サイドバーとインスペクタの開閉、ナビゲータの種類）が変わったときに呼ぶ。
    /// ドラッグ中は続けて呼ばれる。まとめるのは受け手（`WorkspaceStateKeeper`）の仕事
    var onLayoutChange: (@MainActor () -> Void)?

    @objc private func splitViewSubviewsDidResize(_ notification: Notification) {
        onLayoutChange?()
    }

    /// 現在のレイアウトを `layout` に写す。インスペクタのない構成では `layout.inspector` に触れない。
    func captureLayout(into layout: inout WindowLayout) {
        layout.selectedNavigator = navigatorViewController.selectedNavigatorID.rawValue
        layout.sidebar = Self.paneLayout(of: navigatorItem, previous: layout.sidebar)
        if let inspectorItem {
            layout.inspector = Self.paneLayout(of: inspectorItem, previous: layout.inspector)
        }
    }

    /// `layout` を当てる。ウィンドウを出す前に呼ぶ。nil の項目と、この構成にない領域（インスペクタ）は既定のままにする。
    func apply(_ layout: WindowLayout) {
        if let navigator = layout.selectedNavigator {
            // 実装済みでない種類は NavigatorViewController が無視する
            navigatorViewController.selectedNavigatorID = NavigatorID(rawValue: navigator)
        }
        _ = view
        splitView.layoutSubtreeIfNeeded()
        if let sidebar = layout.sidebar {
            apply(sidebar, to: navigatorItem) { [splitView] width in
                splitView.setPosition(width, ofDividerAt: 0)
            }
        }
        if let inspectorItem, let inspector = layout.inspector {
            apply(inspector, to: inspectorItem) { [splitView] width in
                let lastDivider = splitView.arrangedSubviews.count - 2
                guard lastDivider >= 0 else { return }
                let position = splitView.bounds.width - splitView.dividerThickness - width
                splitView.setPosition(position, ofDividerAt: lastDivider)
                // 写すときはインスペクタの中身の幅を読むので、区切りの太さの扱いの差を中身の幅で直す
                splitView.layoutSubtreeIfNeeded()
                let difference = inspectorItem.viewController.view.frame.width - width
                if abs(difference) >= 0.5 {
                    splitView.setPosition(position + difference, ofDividerAt: lastDivider)
                }
            }
        }
    }

    /// 幅を当ててから畳む。畳んだ領域を開くと、当てた幅に戻る
    private func apply(_ pane: PaneLayout, to item: NSSplitViewItem, setWidth: (CGFloat) -> Void) {
        if let width = pane.width {
            if item.isCollapsed {
                item.isCollapsed = false
            }
            splitView.layoutSubtreeIfNeeded()
            setWidth(CGFloat(width))
            splitView.layoutSubtreeIfNeeded()
        }
        if item.isCollapsed != pane.isCollapsed {
            item.isCollapsed = pane.isCollapsed
        }
    }

    /// 領域の開閉と幅。畳んでいる間は、畳む前の幅（`previous`）を保つ
    private static func paneLayout(of item: NSSplitViewItem, previous: PaneLayout?) -> PaneLayout {
        if item.isCollapsed {
            return PaneLayout(isCollapsed: true, width: previous?.width)
        }
        let width = Double(item.viewController.view.frame.width)
        return PaneLayout(isCollapsed: false, width: width > 0 ? width : previous?.width)
    }
}
