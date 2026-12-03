import AppKit
import WorkspaceKit
import os

/// 1 つのワークスペース（フォルダ）のウィンドウ（設計書 2.2）。
///
/// タイトルはフォルダ名で、プロキシアイコンを付ける（WS-03）。中身は仕様 3.1 の領域の分割
/// （`WorkspaceSplitViewController`）とツールバー（`WorkspaceToolbar`）で構成する。
///
/// ウィンドウの状態（WS-05）は `stateKeeper` が読み書きする。`prepare()` で状態を読んでレイアウト、ツリーの展開状態、
/// 開いているタブ（T11）を当ててから、ウィンドウを出す。AppKit の復元に記録するのはフォルダの正規化パスだけ
/// （`encodeRestorableState(with:)`）。
///
/// 中央のタブ（`EditorTabsViewController`。設計書 2.3）はタブがあるときだけ中央の領域に載せる。
/// タブを移るコマンド（ウインドウ > 前の／次のタブを選択）はここで受ける（フォーカスがツリーにあっても届くように）。
///
/// クイックオープン（ファイル > クイックオープン…、⇧⌘O。T20）のパネルもここで持つ。制限モードでも使える。
///
/// 信頼の状態（WS-07）も `prepare()` で読み、制限モードの表示を当てる。記録がなければ、ウィンドウが画面に出てから
/// 確認をシートで出す（`requestTrustDecisionIfNeeded()`。設計書 2.2）。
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
    /// 信頼の扱い（WS-07）
    let trustPolicy: WorkspaceTrustPolicy
    /// 中央のタブ（T11）
    let editorTabs: EditorTabsViewController

    /// 新しいウィンドウの中身の大きさ
    static let defaultContentSize = NSSize(width: 1100, height: 720)

    /// - Parameters:
    ///   - settings: エディタが使う設定
    ///   - fileCommands: ファイルのコマンドが使うペーストボード、Finder に表示、デフォルトのアプリで開く（テストで差し替える）
    init(
        session: WorkspaceSession,
        folderIdentity: WorkspaceFolder.Identity,
        stateKeeper: WorkspaceStateKeeper,
        trustPolicy: WorkspaceTrustPolicy,
        settings: AppSettings,
        fileCommands: FileCommandEnvironment = .live()
    ) {
        self.session = session
        self.folderIdentity = folderIdentity
        self.stateKeeper = stateKeeper
        self.trustPolicy = trustPolicy
        let editorArea = EditorAreaViewController()
        let editorTabs = EditorTabsViewController(
            documents: session.documents,
            settings: settings,
            locator: WorkspaceFileLocator(session: session),
            commands: fileCommands
        )
        editorTabs.onHasTabsChange = { [weak editorArea, weak editorTabs] hasTabs in
            editorArea?.contentViewController = hasTabs ? editorTabs : nil
        }
        self.editorTabs = editorTabs
        splitViewController = WorkspaceSplitViewController(
            navigator: NavigatorViewController(
                navigators: NavigatorDescriptor.available(for: session, fileCommands: fileCommands)
            ),
            editorArea: editorArea,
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

    isolated deinit {
        expandedPathsObservation?.cancel()
        openDocumentsObservation?.cancel()
        trustObservation?.cancel()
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

    /// ツリーの展開状態の購読。復元の後に始め、閉じるときに止める
    private var expandedPathsObservation: Task<Void, Never>?
    /// 開いているタブの状態の購読。復元の後に始め、閉じるときに止める
    private var openDocumentsObservation: Task<Void, Never>?

    /// 状態と信頼の記録を読み、レイアウト、ツリーの展開状態、開いているタブ、制限モードの表示を当てて、
    /// 以後の変化を保存するようにする。ウィンドウを出す前に呼ぶ。2 回目以降の呼び出しは、最初の準備が終わるのを待つだけ。
    func prepare() async {
        if preparation == nil {
            preparation = Task { [weak self, stateKeeper, splitViewController] in
                await stateKeeper.load()
                splitViewController.apply(stateKeeper.windowState.layout)
                splitViewController.onLayoutChange = { [weak self] in self?.recordLayout() }
                self?.restoreFileTree()
                await self?.restoreOpenDocuments()
                await self?.prepareTrust()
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

    /// ツリーの展開状態を復元し、以後の変化を保存する（WS-05、設計書 7.2）。
    ///
    /// 存在しなくなったフォルダは、親を読んだ時点でモデルが除く。購読を復元の後に始めるのは、
    /// 読み込む前の空の集合で保存済みの状態を上書きしないため。選択とスクロール位置は保存しない。
    private func restoreFileTree() {
        let tree = session.fileTree
        tree.restoreExpandedPaths(stateKeeper.windowState.fileTree.expandedPaths)
        expandedPathsObservation = Task { [weak self] in
            for await paths in Observations({ tree.expandedPaths }) {
                guard let self else { return }
                self.stateKeeper.update { $0.fileTree = FileTreeState(expandedPaths: paths) }
            }
        }
    }

    /// 開いているタブを復元し、以後の変化を保存する（WS-05、設計書 7.2）。
    ///
    /// 存在しないファイルのタブは除き、選択中のタブだけを読み始める（ほかのタブは選ばれたときに読む）。
    /// 購読を復元の後に始めるのは、復元する前の空の一覧で保存済みの状態を上書きしないため。
    private func restoreOpenDocuments() async {
        let documents = session.documents
        await documents.restore(stateKeeper.windowState.openDocuments)
        editorTabs.startObserving()
        openDocumentsObservation = Task { [weak self] in
            for await state in Observations({ documents.state }) {
                guard let self else { return }
                self.stateKeeper.update { $0.openDocuments = state }
            }
        }
    }

    /// 購読がまだ届けていない変化も含めて、今の状態を写す（閉じるときと終了時。値が同じなら何もしない）
    func recordCurrentState() {
        guard isPrepared else { return }
        editorTabs.selectedDocumentViewController?.recordViewState()
        stateKeeper.update { state in
            state.fileTree = FileTreeState(expandedPaths: session.fileTree.expandedPaths)
            state.openDocuments = session.documents.state
        }
    }

    // MARK: - タブのコマンド（設計書 2.3）

    /// ウインドウ > 次のタブを選択（⇧⌘]）。右端では左端へ回る
    @objc func selectNextEditorTab(_ sender: Any?) {
        guard canSwitchEditorTabs else { return }
        session.documents.selectNext()
    }

    /// ウインドウ > 前のタブを選択（⇧⌘[）。左端では右端へ回る
    @objc func selectPreviousEditorTab(_ sender: Any?) {
        guard canSwitchEditorTabs else { return }
        session.documents.selectPrevious()
    }

    /// タブを移れるか（タブが 2 つ以上）
    var canSwitchEditorTabs: Bool {
        session.documents.documents.count >= 2
    }

    // MARK: - クイックオープン（NAV-01、設計書 2.5）

    /// クイックオープンのパネル。最初に出すときに作る
    private(set) var quickOpenController: QuickOpenPanelController?

    private var quickOpen: QuickOpenPanelController {
        if let quickOpenController { return quickOpenController }
        let controller = QuickOpenPanelController(session: session)
        quickOpenController = controller
        return controller
    }

    /// ファイル > クイックオープン…（⇧⌘O）。パネルを出す。出していれば入力を全選択し直す。
    /// ワークスペースのウィンドウがなければ受け手がいないので、項目は無効になる
    @objc func showQuickOpen(_ sender: Any?) {
        guard let window else { return }
        quickOpen.show(over: window)
    }

    // MARK: - 信頼確認と制限モード（WS-07、設計書 2.2）

    /// 確認を出す必要がある（未確認のまま、まだ確認を出していない）
    private(set) var needsTrustDecision = false
    /// 確認のシート（初めて開くときか、信頼済みに切り替えるとき）を出している
    private(set) var isPresentingTrustPrompt = false
    private var trustObservation: Task<Void, Never>?
    private static let trustLogger = Logger(subsystem: AppLog.subsystem, category: "App.trust")

    /// 信頼の記録を読む（DEBUG の `.assumeTrusted` では信頼済みにする）。制限モードの表示を当て、以後の変化を購読する
    private func prepareTrust() async {
        switch trustPolicy {
        case .ask:
            await session.loadTrust()
        case .assumeTrusted:
            // 記録の読み書き先を持たないセッションなので、メモリ上だけで変わり、失敗しない
            try? await session.decideTrust(.trusted)
        }
        trustDidChange(session.trust)
        observeTrust()
    }

    /// `session.trust` の変化を受けて、制限モードの表示を切り替える（設計書 2.4）。購読はウィンドウを閉じるときに止める
    private func observeTrust() {
        guard trustObservation == nil else { return }
        let session = session
        trustObservation = Task { [weak self] in
            for await trust in Observations({ session.trust }) {
                guard let self else { return }
                self.trustDidChange(trust)
            }
        }
    }

    private func trustDidChange(_ trust: WorkspaceTrust) {
        toolbar.setRestrictedModeIndicatorVisible(trust != .trusted)
        if trust != .undetermined {
            needsTrustDecision = false
        }
    }

    /// 未確認なら、確認をシートで出す。ウィンドウが画面に出ていなければ保留し、出たときに出す。
    /// `openWorkspace(at:)` はウィンドウを前面に出した後、`restoreWorkspace(at:)` は状態を当てた後に呼ぶ。
    func requestTrustDecisionIfNeeded() {
        guard case .ask = trustPolicy, session.trust == .undetermined else { return }
        needsTrustDecision = true
        presentPendingTrustPromptIfPossible()
    }

    /// 保留している確認を、出せるなら出す
    private func presentPendingTrustPromptIfPossible() {
        guard needsTrustDecision, !isPresentingTrustPrompt, session.trust == .undetermined,
              case .ask(_, let prompter) = trustPolicy,
              let window, prompter.canPresent(on: window)
        else { return }
        isPresentingTrustPrompt = true
        let folderName = window.title
        Task {
            let decision = await prompter.askForDecision(folderName: folderName, on: window)
            isPresentingTrustPrompt = false
            // ボタンで選ばれなかったら記録しない。未確認のまま、次に開くときにまた確認する
            guard let decision else { return }
            needsTrustDecision = false
            await decide(decision)
        }
    }

    /// ツールバーの制限モードの表示と、ファイル > フォルダを信頼… の受け手。確認してから信頼済みにする
    @objc func trustWorkspace(_ sender: Any?) {
        guard canSwitchToTrusted, case .ask(_, let prompter) = trustPolicy, let window else { return }
        isPresentingTrustPrompt = true
        let folderName = window.title
        Task {
            let confirmed = await prompter.confirmTrust(folderName: folderName, on: window)
            isPresentingTrustPrompt = false
            guard confirmed else { return }
            needsTrustDecision = false
            await decide(.trusted)
        }
    }

    /// 信頼済みに切り替えられるか（制限モードか未確認で、確認のシートを出していない）
    var canSwitchToTrusted: Bool {
        !session.isTrusted && !isPresentingTrustPrompt
    }

    /// 判定を記録する。記録に失敗しても、このウィンドウでは選んだとおりにする（ログに残し、知らせない）
    private func decide(_ decision: TrustDecision) async {
        do {
            try await session.decideTrust(decision)
        } catch {
            Self.trustLogger.error("Could not record the trust decision: \(String(describing: error), privacy: .private)")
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
        recordCurrentState()
        expandedPathsObservation?.cancel()
        expandedPathsObservation = nil
        openDocumentsObservation?.cancel()
        openDocumentsObservation = nil
        editorTabs.stopObserving()
        trustObservation?.cancel()
        trustObservation = nil
        quickOpenController?.dismiss(restoringFocus: false)
        // 閉じるときは待たずに保存を始める。終わるまでの保存は WorkspaceWindowManager が持つ
        stateKeeper.saveNow()
        onClose?(self)
    }

    /// 復元や、しまってあったウィンドウが画面に出たときに、保留している信頼の確認を出す
    func windowDidChangeOcclusionState(_ notification: Notification) {
        presentPendingTrustPromptIfPossible()
    }

    func windowDidBecomeMain(_ notification: Notification) {
        presentPendingTrustPromptIfPossible()
    }
}

extension WorkspaceWindowController: NSMenuItemValidation {
    /// ファイル > フォルダを信頼… は、制限モード（未確認を含む）のときだけ有効。タブを移るコマンドはタブが 2 つ以上のときだけ。
    /// 行へ移動と検索の項目は選択中のタブがエディタを出しているときだけ（T19。検索の項目はさらにエディタの標準の検証に従う）
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(trustWorkspace(_:)):
            canSwitchToTrusted
        case #selector(selectNextEditorTab(_:)), #selector(selectPreviousEditorTab(_:)):
            canSwitchEditorTabs
        case #selector(jumpToLine(_:)):
            canJumpToLine
        case #selector(performTextFinderAction(_:)):
            validateTextFinderItem(menuItem)
        default:
            true
        }
    }
}
