import AppKit
import WorkspaceKit

/// ナビゲータの種類の識別子。T03 でウィンドウの状態に保存する値にもなるので、文字列で持つ。
struct NavigatorID: RawRepresentable, Hashable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// ファイル（FT）
    static let files = NavigatorID(rawValue: "files")
    /// 変更（T40。GIT-01）
    static let changes = NavigatorID(rawValue: "changes")
}

/// ナビゲータの 1 つの種類。切り替えの区画の見た目と、中身のビューコントローラの作り方を持つ。
struct NavigatorDescriptor {
    let id: NavigatorID
    /// 切り替えの区画のヘルプタグと、VoiceOver の読み上げに使う名前
    let title: String
    /// 切り替えの区画に出す SF Symbols の名前
    let symbolName: String
    /// 中身を作る。最初に選ばれたときに 1 回だけ呼ぶ
    let makeViewController: @MainActor () -> NSViewController

    /// 実装済みのナビゲータ（切り替えに並ぶ順）。
    ///
    /// 仕様 3.1 の「検索」（NAV-02、P1）は、実装したときにここへ足す。
    /// 2 つ以上になると、ナビゲータの上部に切り替え（`NSSegmentedControl`）が出る。切り替えのメニュー項目は「表示」>「ナビゲータ」（設計書 2.3）
    static func available(
        for session: WorkspaceSession, fileCommands: FileCommandEnvironment, settings: AppSettings
    ) -> [NavigatorDescriptor] {
        [files(session: session, commands: fileCommands), changes(session: session, commands: fileCommands, settings: settings)]
    }

    /// 変更のナビゲータ（`ChangesNavigatorViewController`。T40）
    static func changes(session: WorkspaceSession, commands: FileCommandEnvironment, settings: AppSettings) -> NavigatorDescriptor {
        NavigatorDescriptor(
            id: .changes,
            title: ChangesPresentation.navigatorTitle,
            symbolName: "plusminus",
            makeViewController: { ChangesNavigatorViewController(session: session, commands: commands, settings: settings) }
        )
    }

    /// ファイルのナビゲータ（`FileNavigatorViewController`）。
    static func files(session: WorkspaceSession, commands: FileCommandEnvironment) -> NavigatorDescriptor {
        NavigatorDescriptor(
            id: .files,
            title: String(localized: "Files", comment: "Name of the navigator that shows the file tree"),
            symbolName: "folder",
            makeViewController: { FileNavigatorViewController(session: session, commands: commands) }
        )
    }
}

/// 左サイドバーのナビゲータ（仕様 3.1、設計書 2.3）。
///
/// 上部の切り替え（`NSSegmentedControl`）で、選んだ種類の中身に入れ替える。切り替えは種類が 2 つ以上あるときだけ出す。
/// 種類が 1 つしかないときに出すと、押しても何も変わらない部品になるためである（HIG、計画 2.1）。
/// 各種類の中身は、最初に選ばれたときに作り、切り替えても破棄しない（展開状態などを保つ）。
final class NavigatorViewController: NSViewController {
    /// UI テストでナビゲータの領域を探すための識別子（NFR-09）
    static let accessibilityIdentifier = "workspace-navigator"
    /// 切り替えの識別子
    static let switcherAccessibilityIdentifier = "navigator-switcher"

    /// 並べるナビゲータ（切り替えの順）
    let navigators: [NavigatorDescriptor]
    /// 上部の切り替え。種類が 1 つのときは nil
    private(set) var switcher: NSSegmentedControl?
    /// 作った中身（種類ごと）
    private var contentViewControllers: [NavigatorID: NSViewController] = [:]
    private let contentContainer = NSView()

    /// 選んでいるナビゲータ。実装済みでない値を設定しても無視する。
    var selectedNavigatorID: NavigatorID {
        didSet {
            guard selectedNavigatorID != oldValue else { return }
            guard navigators.contains(where: { $0.id == selectedNavigatorID }) else {
                selectedNavigatorID = oldValue
                return
            }
            if isViewLoaded {
                showSelectedNavigator()
            }
            onSelectedNavigatorChange?()
        }
    }

    /// 選んでいるナビゲータが変わったときに呼ぶ。ウィンドウの状態の保存（T03）に使う
    var onSelectedNavigatorChange: (@MainActor () -> Void)?

    /// 選んでいるナビゲータの中身。ビューを読み込むまでは nil
    var selectedContentViewController: NSViewController? {
        contentViewControllers[selectedNavigatorID]
    }

    /// ファイルのナビゲータ。まだ作っていなければ nil（ビューを読み込むと、選んでいる種類の中身が作られる）
    var fileNavigator: FileNavigatorViewController? {
        contentViewControllers[.files] as? FileNavigatorViewController
    }

    /// 変更のナビゲータ。まだ作っていなければ nil
    var changesNavigator: ChangesNavigatorViewController? {
        contentViewControllers[.changes] as? ChangesNavigatorViewController
    }

    /// `id` のナビゲータを選んで表示し、その中身にフォーカスを移す（表示 > ナビゲータ。T40）
    func showNavigator(_ id: NavigatorID) {
        loadViewIfNeeded()
        selectedNavigatorID = id
        guard selectedNavigatorID == id, let responder = preferredFirstResponder else { return }
        view.window?.makeFirstResponder(responder)
    }

    /// 選んでいるナビゲータでフォーカスを置くビュー（ファイルならツリー）。中身を作る前は nil
    var preferredFirstResponder: NSView? {
        guard let content = selectedContentViewController else { return nil }
        return switch content {
        case let changes as ChangesNavigatorViewController: changes.preferredFirstResponder
        case let files as FileNavigatorViewController: files.outlineView
        default: content.view
        }
    }

    /// ウィンドウを開いたときのフォーカスは、選んでいるナビゲータの中身に置く（復元でも同じ。計画 1 の G24）。
    /// 指定しないと、AppKit がキービューの順の最初（左上の切り替え）にフォーカスを置く（UI テストで見つけた）
    override func viewWillAppear() {
        super.viewWillAppear()
        if let window = view.window, let responder = preferredFirstResponder {
            window.initialFirstResponder = responder
        }
    }

    /// ファイルのナビゲータを選んで表示し、返す（ウィンドウの段で受けた新規作成。T14、設計書 2.5）
    func showFileNavigator() -> FileNavigatorViewController? {
        loadViewIfNeeded()
        selectedNavigatorID = .files
        return fileNavigator
    }

    /// - Parameter navigators: 並べるナビゲータ。空にはできない
    init(navigators: [NavigatorDescriptor]) {
        precondition(!navigators.isEmpty, "A navigator needs at least one kind")
        self.navigators = navigators
        selectedNavigatorID = navigators[0].id
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityLabel(String(localized: "Navigator", comment: "Accessibility label of the left sidebar area"))
        view.setAccessibilityIdentifier(Self.accessibilityIdentifier)

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        if navigators.count > 1 {
            let switcher = makeSwitcher()
            switcher.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(switcher)
            // サイドバーはタイトルバーの下まで広がるので、切り替えはセーフエリアの上端に置く
            NSLayoutConstraint.activate([
                switcher.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
                switcher.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
                switcher.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
                contentContainer.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 4),
            ])
            self.switcher = switcher
        } else {
            // 中身のスクロールビューがタイトルバーの分の余白を自分で取るので、上端まで広げる
            contentContainer.topAnchor.constraint(equalTo: view.topAnchor).isActive = true
        }
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        showSelectedNavigator()
    }

    private func makeSwitcher() -> NSSegmentedControl {
        let images = navigators.map { navigator in
            NSImage(systemSymbolName: navigator.symbolName, accessibilityDescription: navigator.title) ?? NSImage()
        }
        let control = NSSegmentedControl(
            images: images, trackingMode: .selectOne, target: self, action: #selector(switcherChanged(_:))
        )
        control.segmentDistribution = .fillEqually
        for (index, navigator) in navigators.enumerated() {
            control.setToolTip(navigator.title, forSegment: index)
        }
        control.setAccessibilityLabel(String(localized: "Navigator", comment: "Accessibility label of the left sidebar area"))
        control.setAccessibilityIdentifier(Self.switcherAccessibilityIdentifier)
        return control
    }

    @objc private func switcherChanged(_ sender: NSSegmentedControl) {
        guard navigators.indices.contains(sender.selectedSegment) else { return }
        selectedNavigatorID = navigators[sender.selectedSegment].id
    }

    /// 選んでいる種類の中身を表示し、切り替えの選択をそろえる。
    private func showSelectedNavigator() {
        guard let index = navigators.firstIndex(where: { $0.id == selectedNavigatorID }) else { return }
        switcher?.selectedSegment = index

        let content: NSViewController
        if let existing = contentViewControllers[selectedNavigatorID] {
            content = existing
        } else {
            content = navigators[index].makeViewController()
            contentViewControllers[selectedNavigatorID] = content
            addChild(content)
        }
        for subview in contentContainer.subviews where subview !== content.view {
            subview.removeFromSuperview()
        }
        guard content.view.superview !== contentContainer else { return }
        content.view.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(content.view)
        NSLayoutConstraint.activate([
            content.view.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            content.view.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            content.view.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            content.view.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
        ])
    }
}
