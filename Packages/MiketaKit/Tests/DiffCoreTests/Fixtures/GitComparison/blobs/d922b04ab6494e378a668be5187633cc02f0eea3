import AppKit
import WorkspaceKit

/// 1 つのワークスペース（フォルダ）のウィンドウ（設計書 2.2）。
///
/// タイトルはフォルダ名で、プロキシアイコンを付ける（WS-03）。中身は仕様 3.1 の領域の分割
/// （`WorkspaceSplitViewController`）とツールバー（`WorkspaceToolbar`）で構成する。
///
/// ウィンドウの状態（WS-05）は `stateKeeper` が読み書きする。`prepare()` で状態を読んでレイアウトを当ててから、
/// ウィンドウを出す。AppKit の復元に記録するのはフォルダの正規化パスだけ（`encodeRestorableState(with:)`）。
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
    /// UI テストでワークスペースのウィンドウを探すための識別子（NFR-09）
    static let windowAccessibilityIdentifier = "workspace-window"
    /// AppKit の復元でウィンドウを見分ける識別子（`WorkspaceWindowRestoration`）
    static let restorationIdentifier = NSUserInterfaceItemIdentifier("workspace-window")
    /// AppKit の復元の状態に記録するフォルダの正規化パスのキー
    static let folderPathRestorationKey = "workspaceFolderPath"

    let session: WorkspaceSession
    /// ウィンドウの状態の読み書き（WS-05、設計書 7.2）。T08 と T11 はここに項目を足して使う
    let stateKeeper: WorkspaceStateKeeper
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

    init(session: WorkspaceSession, folderIdentity: WorkspaceFolder.Identity, stateKeeper: WorkspaceStateKeeper) {
        self.session = session
        self.folderIdentity = folderIdentity
        self.stateKeeper = stateKeeper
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
        // AppKit の復元（NFR-08）。位置と大きさは AppKit が記録し、フォルダのパスはこのコントローラが記録する
        window.identifier = Self.restorationIdentifier
        window.restorationClass = WorkspaceWindowRestoration.self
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

    // MARK: - ウィンドウの状態（WS-05）

    /// 状態を読み終えてレイアウトを当てたか
    private(set) var isPrepared = false
    private var preparation: Task<Void, Never>?

    /// 状態を読み、レイアウトを当てて、以後の変化を保存するようにする。ウィンドウを出す前に呼ぶ。
    /// 2 回目以降の呼び出しは、最初の準備が終わるのを待つだけ。
    func prepare() async {
        if preparation == nil {
            preparation = Task { [weak self, stateKeeper, splitViewController] in
                await stateKeeper.load()
                splitViewController.apply(stateKeeper.windowState.layout)
                splitViewController.onLayoutChange = { [weak self] in self?.recordLayout() }
            }
        }
        await preparation?.value
        isPrepared = true
    }

    /// 現在のレイアウトを状態に写す。値が変わったときだけ、まとめて保存される
    private func recordLayout() {
        stateKeeper.update { state in
            splitViewController.captureLayout(into: &state.layout)
        }
    }

    // MARK: - AppKit の復元（設計書 2.2）

    /// 記録するのはフォルダの正規化パスだけ。タブやレイアウトは状態のファイルから読む
    override func encodeRestorableState(with coder: NSCoder) {
        super.encodeRestorableState(with: coder)
        coder.encode(stateKeeper.workspaceID.normalizedPath as NSString, forKey: Self.folderPathRestorationKey)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        // 閉じるときは待たずに保存を始める。終わるまでの保存は WorkspaceWindowManager が持つ
        stateKeeper.saveNow()
        onClose?(self)
    }
}
