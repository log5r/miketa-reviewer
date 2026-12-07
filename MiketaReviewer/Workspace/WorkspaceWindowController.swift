import AppKit
import DiffCore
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
///
/// ウィンドウがメインでなくなったとき（`windowDidResignMain`）とアプリが非アクティブになったとき
/// （`WorkspaceWindowManager.autosaveAllWindows()`）に、未保存の文書を自動で保存する（`requestAutosave()`。T13、ED-08）。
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
    /// 保存と閉じるときの確認（T12。設計書 2.2）
    let unsavedChangesPrompter: any UnsavedChangesPrompting
    /// 設定（自動保存の方針を読む。T13）
    let settings: AppSettings
    /// ブランチとリモート操作のシート（T48。テストで差し替える）
    let sourceControlPrompter: any SourceControlPrompting
    /// ウィンドウのエージェントのセッションと会話（T63、T64）。ホストがエージェントを持たなければ nil
    let agentArea: AgentArea?
    /// 送る前の未保存の確認（T75）。ウィンドウができる前にエージェントの領域へ渡すので、ウィンドウは後から入れる
    let unsavedSendPrompt: UnsavedSendPrompt
    /// エージェントが作業中のときに閉じる前に確かめる部品（T76）
    let agentStopPrompter: any AgentStopPrompting
    /// 閉じたときに始めた、エージェントのセッションを閉じる処理（T76。`WorkspaceWindowManager` が終わるまで持つ）
    private(set) var agentClosing: Task<Void, Never>?
    /// インスペクタの対話パネル（T64）
    let agentPanel: AgentPanelViewController
    /// エージェントの領域の状態の保存の購読（T64。`+Agent`）
    var agentStateObservation: Task<Void, Never>?
    /// エージェントのメニューのコマンドの処理（テストで終わりを待つ）
    var agentCommandTask: Task<Void, Never>?
    /// 応答を待っている権限要求の購読（T68。片付いた提案のタブを閉じる）
    var proposalObservation: Task<Void, Never>?
    /// ツールバーのエージェントの項目の購読（T74。`+Agent`）
    var agentToolbarObservation: Task<Void, Never>?
    /// 「セッションを再開…」で一覧から選ばせる（T69）。既定はシート。テストは差し替える
    var chooseAgentSession: @MainActor (
        NSWindow?, AgentSessionReference?, @escaping @MainActor () async -> [AgentSessionListItem]
    ) async -> AgentSessionListItem? = { window, current, load in
        await AgentSessionListSheet.run(in: window, current: current, load: load)
    }

    /// 新しいウィンドウの中身の大きさ
    static let defaultContentSize = NSSize(width: 1100, height: 720)

    /// - Parameters:
    ///   - settings: エディタが使う設定
    ///   - fileCommands: ファイルのコマンドが使うペーストボード、Finder に表示、デフォルトのアプリで開く（テストで差し替える）
    ///   - agentHosting: エージェントのプロバイダを得る口。省くとセッションのホストを使う（テストで差し替える）
    ///   - attention: エージェントのターンの終わりと権限要求を知らせる先（T74。アプリ全体で 1 つ）。nil なら知らせない
    ///   - agentStopPrompter: エージェントが作業中のときに閉じる前に確かめる部品（T76。テストで差し替える）
    init(
        session: WorkspaceSession,
        folderIdentity: WorkspaceFolder.Identity,
        stateKeeper: WorkspaceStateKeeper,
        trustPolicy: WorkspaceTrustPolicy,
        settings: AppSettings,
        fileCommands: FileCommandEnvironment = .live(),
        unsavedChangesPrompter: any UnsavedChangesPrompting = UnsavedChangesAlert(),
        sourceControlPrompter: any SourceControlPrompting = SourceControlAlert(),
        agentHosting: (any AgentHosting)? = nil,
        attention: AgentAttentionCenter? = nil,
        agentStopPrompter: any AgentStopPrompting = AgentStopAlert()
    ) {
        self.agentStopPrompter = agentStopPrompter
        self.session = session
        self.folderIdentity = folderIdentity
        self.stateKeeper = stateKeeper
        self.trustPolicy = trustPolicy
        self.unsavedChangesPrompter = unsavedChangesPrompter
        self.sourceControlPrompter = sourceControlPrompter
        self.settings = settings
        let editorArea = EditorAreaViewController()
        let editorTabs = EditorTabsViewController(
            documents: session.documents,
            settings: settings,
            locator: WorkspaceFileLocator(session: session),
            commands: fileCommands
        )
        editorTabs.diffLineOperator = session.repository
        editorTabs.reviewComments = session.reviewComments
        editorTabs.changeMarkerBaseProvider = session.repository
        editorTabs.onHasTabsChange = { [weak editorArea, weak editorTabs] hasTabs in
            editorArea?.contentViewController = hasTabs ? editorTabs : nil
        }
        self.editorTabs = editorTabs
        let hosting = agentHosting ?? (session.host as? any AgentHosting)
        let notifier = AgentTurnNotifier(
            center: attention, workspaceID: stateKeeper.workspaceID.hexDigest, folderName: session.rootURL.lastPathComponent
        )
        let unsavedSendPrompt = UnsavedSendPrompt(prompter: unsavedChangesPrompter)
        self.unsavedSendPrompt = unsavedSendPrompt
        let agentArea = Self.makeAgentArea(
            session: session, hosting: hosting, stateDirectory: stateKeeper.directoryURL, notifier: notifier,
            settings: settings, unsavedSendPrompt: unsavedSendPrompt
        )
        self.agentArea = agentArea
        let agentPanel = AgentPanelViewController(
            model: Self.makeAgentPanelModel(session: session, area: agentArea, hosting: hosting),
            links: ChatFileLinks(rootURL: session.rootURL),
            mentions: ChatMentionSource(session: session),
            reviewComments: session.reviewComments,
            sendKey: { [settings] in settings.agentSendKey }
        )
        // 会話のファイルの参照は、プレビュータブで開いてその行へ移る（T65。ツリーのクリックと同じ開き方）
        agentPanel.onOpenLocation = { [weak session] location in
            session?.requestOpen(FileOpenRequest(
                path: location.path, presentation: .preview, movesFocusToEditor: true,
                line: location.line, column: location.column
            ))
        }
        // 権限要求の行の「差分を表示」は、提案のタブを固定で開く（T68）
        agentPanel.onShowProposal = { [weak session] proposal in
            session?.documents.openProposal(proposal)
        }
        // ターンの要約のファイルと「このセッション全体の変更を表示」は、ターンの差分のタブをプレビューで開く（T70）
        agentPanel.onShowTurnChange = { [weak session] target in
            if session?.documents.openTurnChange(target, presentation: .preview) == nil {
                NSSound.beep()
            }
        }
        self.agentPanel = agentPanel
        splitViewController = WorkspaceSplitViewController(
            navigator: NavigatorViewController(
                navigators: NavigatorDescriptor.available(for: session, fileCommands: fileCommands, settings: settings)
            ),
            editorArea: editorArea,
            inspector: agentPanel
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
        splitViewController.apply(WindowLayout(sidebar: PaneLayout(isCollapsed: false, width: 260)))
        super.init(window: window)
        unsavedSendPrompt.window = window
        window.delegate = self
        toolbar.branchMenuDelegate = self
        Self.applyTitle(of: session.rootURL, to: window)
        // コメントの下書きの一覧の「開く」は、そのコメントの差分を開いてコメントの行を見せる（T71）
        agentPanel.onOpenReviewComment = { [weak self] id in
            self?.openReviewComment(id)
        }
        // 送信のプロンプトのパスは、ワークスペースの根から（外のファイルはリポジトリの根までさかのぼる。T72）
        agentPanel.workspacePrefix = { [weak session] in
            guard let session, case .loaded(let snapshot) = session.repository.state else { return [] }
            return snapshot.mapping.workspacePrefix
        }
        editorTabs.workspacePrefix = agentPanel.workspacePrefix
        editorTabs.onCloseRequest = { [weak self] document in
            self?.closeEditorTab(document)
        }
        // 外部変更と自動保存のバナーの操作（T13。設計書 2.2）
        editorTabs.onSaveRequest = { [weak self] document in
            guard let self else { return }
            self.bannerSaveTask = Task { await self.save(document) }
        }
        editorTabs.onRecreateRequest = { [weak self] document in
            guard let self else { return }
            self.bannerSaveTask = Task { await self.recreate(document) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        expandedPathsObservation?.cancel()
        openDocumentsObservation?.cancel()
        editedObservation?.cancel()
        trustObservation?.cancel()
        turnChangeRestoration?.cancel()
        subtitleObservation?.cancel()
        diffTabObservation?.cancel()
        sourceControlObservation?.cancel()
        sourceControlTask?.cancel()
        agentStateObservation?.cancel()
        agentCommandTask?.cancel()
        proposalObservation?.cancel()
        agentToolbarObservation?.cancel()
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
                await self?.restoreAgentArea()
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
        updateAgentDetection()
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
                self.stateSubscriptionDidDeliver()
            }
        }
    }

    /// 購読が写した状態を待っている条件（テスト用）
    private var subscribedStateWaiters: [(condition: (WindowState) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

    /// 状態の保存の購読（ツリーの展開状態、開いているタブ）が `stateKeeper` に写した状態が `condition` を満たすまで待つ
    /// （テスト用の入口。設計書 7.2）。呼んだ時点で満たしていれば、すぐに返る。実時間では待たない
    func waitForSubscribedState(where condition: @escaping (WindowState) -> Bool) async {
        guard !condition(stateKeeper.windowState) else { return }
        await withCheckedContinuation { continuation in
            subscribedStateWaiters.append((condition, continuation))
        }
    }

    /// 購読が状態を写した。満たされた待ちを返す
    private func stateSubscriptionDidDeliver() {
        guard !subscribedStateWaiters.isEmpty else { return }
        let state = stateKeeper.windowState
        var waiting: [(condition: (WindowState) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in subscribedStateWaiters {
            if waiter.condition(state) {
                waiter.continuation.resume()
            } else {
                waiting.append(waiter)
            }
        }
        subscribedStateWaiters = waiting
    }

    /// 開いているタブを復元し、以後の変化を保存する（WS-05、設計書 7.2）。
    ///
    /// 存在しないファイルのタブは除き、選択中のタブだけを読み始める（ほかのタブは選ばれたときに読む）。
    /// 購読を復元の後に始めるのは、復元する前の空の一覧で保存済みの状態を上書きしないため。
    private func restoreOpenDocuments() async {
        let documents = session.documents
        await documents.restore(stateKeeper.windowState.openDocuments)
        editorTabs.startObserving()
        observeEditedState()
        openDocumentsObservation = Task { [weak self] in
            for await state in Observations({ documents.state }) {
                guard let self else { return }
                self.stateKeeper.update { $0.openDocuments = state }
                self.stateSubscriptionDidDeliver()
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

    // MARK: - 保存（T12。設計書 2.2、2.3）

    /// 未保存の表示の購読。復元の後に始め、閉じるときに止める
    private var editedObservation: Task<Void, Never>?

    /// どれかの文書が未保存の間だけ、ウィンドウの `isDocumentEdited`（閉じるボタンの点）を真にする
    private func observeEditedState() {
        guard editedObservation == nil else { return }
        let documents = session.documents
        editedObservation = Task { [weak self] in
            for await edited in Observations({ documents.documents.contains(where: \.hasUnsavedChanges) }) {
                guard let self else { return }
                self.window?.isDocumentEdited = edited
            }
        }
    }

    /// ファイル > 保存（⌘S）。選択中のタブの文書を保存する（未保存の変更がなければ書かない）
    @objc func saveDocument(_ sender: Any?) {
        guard canSaveSelectedDocument, let document = session.documents.selected else { return }
        Task { await save(document) }
    }

    /// ファイル > すべてを保存（⌥⌘S）。このウィンドウの未保存の文書を、タブの並び順に保存する
    @objc func saveAllEditorDocuments(_ sender: Any?) {
        guard hasUnsavedDocuments else { return }
        Task { await saveAll() }
    }

    /// 保存できるか（選択中のタブがテキスト）
    var canSaveSelectedDocument: Bool {
        session.documents.selected?.textDocument != nil
    }

    /// このウィンドウに未保存の文書があるか
    var hasUnsavedDocuments: Bool {
        !session.documents.documentsWithUnsavedChanges.isEmpty
    }

    /// 文書を保存し、失敗したら知らせる。保存できたら true（キャンセルと失敗は false）
    @discardableResult
    func save(_ document: OpenDocument) async -> Bool {
        let result = await session.documents.save(document, unrepresentableCharacters: unrepresentableCharacterHandling)
        guard result == .saved else {
            await reportSaveFailure(result, of: document)
            return false
        }
        return true
    }

    /// 未保存の文書をすべて保存し、失敗した文書を順に知らせる。すべて保存できたら true
    @discardableResult
    func saveAll() async -> Bool {
        let outcomes = await session.documents.saveAll(unrepresentableCharacters: unrepresentableCharacterHandling)
        var savedAll = true
        for outcome in outcomes where outcome.result != .saved {
            savedAll = false
            await reportSaveFailure(outcome.result, of: outcome.document)
        }
        return savedAll
    }

    /// 表せない文字の扱い（仕様 ED-05）。その文書のタブを選んでから、「UTF-8 で保存」か「キャンセル」を尋ねる
    private var unrepresentableCharacterHandling: UnrepresentableCharacterHandling {
        .ask { [weak self] characters in
            guard let self, let window = self.window, !characters.document.isClosed else { return false }
            self.session.documents.select(characters.document)
            return await self.unsavedChangesPrompter.askToSaveAsUTF8(
                documentName: characters.document.name, encoding: characters.encoding, on: window
            )
        }
    }

    /// 「保存して作り直す」（T13。ディスク上にない文書のバナー）。元のパスに書き、失敗したら知らせる。作り直せたら true
    @discardableResult
    func recreate(_ document: OpenDocument) async -> Bool {
        let result = await session.documents.recreate(document, unrepresentableCharacters: unrepresentableCharacterHandling)
        guard result == .saved else {
            await reportSaveFailure(result, of: document)
            return false
        }
        return true
    }

    /// バナーの「保存」「保存して作り直す」で始めた保存（テストで終わりを待つ）
    private(set) var bannerSaveTask: Task<Void, Never>?

    private func reportSaveFailure(_ result: DocumentSaveResult, of document: OpenDocument) async {
        guard let content = ErrorPresenter.content(forSaving: document.name, result: result), let window else { return }
        await unsavedChangesPrompter.reportSaveFailure(content, on: window)
    }

    // MARK: - 自動保存（T13。仕様 ED-08。設計書 2.2）

    /// 自動保存を止めるか（終了の流れの最中）。`WorkspaceWindowManager` が設定する
    var suspendsAutosave: (@MainActor () -> Bool)?
    /// 動いている自動保存（テストで終わりを待つ）
    private(set) var autosaveTask: Task<Void, Never>?
    /// 自動保存の最中に、もう一度求められた
    private var needsAutosaveAgain = false
    /// ウィンドウを閉じた（`windowWillClose` の後）。閉じたウィンドウの文書は自動保存しない
    private var hasClosedWindow = false

    /// 今、自動保存してよいか。設定で切ったとき、閉じる確認の流れ（タブ、ウィンドウ、終了）の最中、ウィンドウを閉じた後、
    /// 終了の流れの最中はしない（利用者がまだ選んでいない、「保存しない」を選んだ文書を書かない）
    var canAutosave: Bool {
        settings.autosavesWhenInactive && !hasClosedWindow && !isClosingWithReview && !(suspendsAutosave?() ?? false)
    }

    /// 未保存の文書を、確かめずに保存する（表せない文字があれば書かない。衝突とディスク上にない文書は除く）。
    /// 結果はモデルが文書の状態に入れ、タブのバナーで知らせる（シートは出さない）。自動保存の最中に求められたら、
    /// 終わった後にもう 1 回だけ行う
    func requestAutosave() {
        guard canAutosave else { return }
        guard autosaveTask == nil else {
            needsAutosaveAgain = true
            return
        }
        autosaveTask = Task { [weak self] in
            while let self {
                self.needsAutosaveAgain = false
                guard self.canAutosave else { break }
                _ = await self.session.documents.autosave(on: .inactive, policy: self.settings.autosavePolicy)
                guard self.needsAutosaveAgain else { break }
            }
            self?.autosaveTask = nil
        }
    }

    // MARK: - 閉じるときの確認（T12。仕様 ED-01、ED-09、NFR-05。設計書 2.2）

    /// 閉じる確認の流れ（ウィンドウを閉じる、終了）の最中か。最中はタブを閉じず、ウィンドウを閉じる流れを重ねない
    private(set) var isReviewingUnsavedChanges = false
    /// 閉じる流れの最中のタブ（同じタブの確認を重ねない）
    private var closingDocuments: Set<ObjectIdentifier> = []
    /// エージェント、下書き、未保存の文書を確かめてウィンドウを閉じる間、重複要求を止める。
    private var isReviewingWindowClose = false
    /// 閉じる流れ（タブ、ウィンドウ、終了）のどれかの最中か
    var isClosingWithReview: Bool {
        isReviewingWindowClose || isReviewingUnsavedChanges || !closingDocuments.isEmpty
    }
    /// 動いている閉じる流れ（テストで終わりを待つ）
    private(set) var closeFlowTask: Task<Void, Never>?

    /// タブを閉じる（⌘W、タブの閉じるボタン）。未保存なら確かめてから閉じる
    func closeEditorTab(_ document: OpenDocument) {
        guard !isReviewingUnsavedChanges, !closingDocuments.contains(ObjectIdentifier(document)) else { return }
        closeFlowTask = Task { _ = await closeEditorTabAfterReview(document) }
    }

    /// 選択中のタブを閉じる（⌘W。`AppDelegate.closeTabOrWindow(_:)` から）
    func closeSelectedEditorTab() {
        guard let selected = session.documents.selected else { return }
        closeEditorTab(selected)
    }

    /// 未保存なら確かめてからタブを閉じる。閉じたら true（キャンセルと保存の失敗では閉じない）
    func closeEditorTabAfterReview(_ document: OpenDocument) async -> Bool {
        let key = ObjectIdentifier(document)
        guard !closingDocuments.contains(key) else { return false }
        closingDocuments.insert(key)
        defer { closingDocuments.remove(key) }
        var discarded: DiscardedRevisions = [:]
        while !document.isClosed {
            // 保存の直後の ⌘W で確認を出さない。保存が失敗しても黙って閉じない
            await session.documents.waitForPendingSaves(of: document)
            guard document.hasUnsavedChanges, !Self.isDiscarded(document, in: discarded) else { break }
            switch await reviewDocument(document) {
            case .saved:
                continue
            case .discarded(let revision):
                discarded = revision
            case .cancelled:
                return false
            }
        }
        if !document.isClosed {
            session.documents.close(document)
        }
        return true
    }

    /// ウィンドウを閉じる前と終了の前の確認。閉じて（終了して）よければ true。
    ///
    /// 保存を待ってから未保存の文書を数え、`reason` があって 2 つ以上なら先に「変更内容を確認…」の確認を出す。
    /// 文書ごとの確認では、そのタブを選んでから尋ねる。キャンセルと保存の失敗で流れ全体をやめる。
    /// 確認を終えた後にもう一度数え、「保存しない」の後に変わった文書や新しく未保存になった文書があれば、また確かめる。
    /// 最後の判定（確かめていない未保存の文書がない）から `await` を挟まずに返すので、呼び出し元は同期のまま閉じられる。
    ///
    /// - Parameter discarded: 既に「保存しない」を選んだ文書の版（終了の流れのやり直しで、尋ね直さないため）
    /// - Returns: 閉じて（終了して）よいかと、「保存しない」を選んだ文書の版（`discarded` を含む）
    func reviewUnsavedChanges(
        summary reason: UnsavedChangesReviewReason?,
        discarded initial: DiscardedRevisions = [:]
    ) async -> (approved: Bool, discarded: DiscardedRevisions) {
        guard !isReviewingUnsavedChanges else { return (false, initial) }
        isReviewingUnsavedChanges = true
        defer { isReviewingUnsavedChanges = false }
        let documents = session.documents
        var discarded = initial
        var asksSummary = reason != nil
        while true {
            await documents.waitForPendingSaves()
            let unsaved = unreviewedUnsavedDocuments(excluding: discarded)
            guard !unsaved.isEmpty else { return (true, discarded) }
            if asksSummary, let reason, unsaved.count >= 2 {
                asksSummary = false
                // 尋ねる前の版を、「変更内容を破棄」を選んだ時点の版とする（シートの間は編集できない）
                let marks = unsaved.reduce(into: DiscardedRevisions()) { $0.merge(Self.revisionMark(of: $1)) { $1 } }
                switch await unsavedChangesPrompter.askToReviewChanges(count: unsaved.count, reason: reason, on: window) {
                case .cancel:
                    return (false, discarded)
                case .discard:
                    discarded.merge(marks) { $1 }
                    continue
                case .review:
                    break
                }
            }
            for document in unsaved where !document.isClosed && document.hasUnsavedChanges {
                switch await reviewDocument(document) {
                case .saved:
                    break
                case .discarded(let revision):
                    discarded.merge(revision) { $1 }
                case .cancelled:
                    return (false, discarded)
                }
            }
        }
    }

    /// 文書の本文の版（テキストの文書の同一性ごと）。「保存しない」を選んだ時点の版を覚える
    typealias DiscardedRevisions = [ObjectIdentifier: UInt64]

    /// 未保存の文書のうち、「保存しない」を選んだ時点から変わっていないものを除いたもの（タブの並び順）
    func unreviewedUnsavedDocuments(excluding discarded: DiscardedRevisions) -> [OpenDocument] {
        session.documents.documentsWithUnsavedChanges.filter { !Self.isDiscarded($0, in: discarded) }
    }

    /// 文書 1 つの確認の結果
    private enum DocumentReview {
        case saved
        /// 「保存しない」。値は選んだ時点の本文の版（文書の同一性ごと）
        case discarded(DiscardedRevisions)
        /// キャンセルか、保存の失敗
        case cancelled
    }

    /// タブを選んで、文書 1 つの確認を出す
    private func reviewDocument(_ document: OpenDocument) async -> DocumentReview {
        guard let window else { return .cancelled }
        session.documents.select(document)
        // シートの間はウィンドウを編集できないので、尋ねる前の版を「保存しない」を選んだ時点の版とする
        let revision = Self.revisionMark(of: document)
        switch await unsavedChangesPrompter.askToSaveChanges(documentName: document.name, on: window) {
        case .save:
            return await save(document) ? .saved : .cancelled
        case .dontSave:
            return .discarded(revision)
        case .cancel:
            return .cancelled
        }
    }

    /// 文書の本文の版の印（テキストの文書の同一性と版）
    static func revisionMark(of document: OpenDocument) -> DiscardedRevisions {
        guard let text = document.textDocument else { return [:] }
        return [ObjectIdentifier(text): text.contentRevision]
    }

    /// 「保存しない」を選んだ時点から変わっていないか
    static func isDiscarded(_ document: OpenDocument, in discarded: DiscardedRevisions) -> Bool {
        guard let text = document.textDocument, let revision = discarded[ObjectIdentifier(text)] else { return false }
        return text.contentRevision == revision
    }

    /// ウィンドウを閉じるのを、エージェントを終える確認（T76）と未保存の確認を済ませるまで止める
    /// （⇧⌘W、閉じるボタン、タブがないときの ⌘W）。エージェントが作業中でなく、下書き、未保存の文書、進行中の保存がなければすぐ閉じる。
    /// あれば確認の流れを始め、閉じてよければ `close()` で閉じる
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // タブを閉じる流れの最中は閉じない（確認を重ねない。流れが終わってから閉じ直せる）
        guard !isClosingWithReview else { return false }
        let needsAgentConfirmation = isAgentWorking
        guard needsAgentConfirmation || !session.reviewComments.drafts.isEmpty || hasUnsavedDocuments || session.documents.documents.contains(where: \.isSaving) else {
            return true
        }
        isReviewingWindowClose = true
        closeFlowTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isReviewingWindowClose = false }
            if needsAgentConfirmation {
                guard await self.agentStopPrompter.confirmStop(.closingWindow, on: self.window) else { return }
            }
            var reviewedDrafts: [ReviewComment] = []
            var discarded: DiscardedRevisions = [:]
            repeat {
                let drafts = self.session.reviewComments.drafts
                if !drafts.isEmpty && drafts != reviewedDrafts {
                    guard await self.unsavedChangesPrompter.confirmDiscardDrafts(count: drafts.count, on: sender) else { return }
                    reviewedDrafts = drafts
                }
                let result = await self.reviewUnsavedChanges(summary: .closingWindow, discarded: discarded)
                guard result.approved else { return }
                discarded = result.discarded
            } while !self.session.reviewComments.drafts.isEmpty && self.session.reviewComments.drafts != reviewedDrafts
            // 最後の判定から await を挟まずに閉じる（確かめていない編集が入る隙間を作らない）。close() は windowShouldClose を呼ばない
            self.window?.close()
        }
        return false
    }

    // MARK: - 信頼確認と制限モード（WS-07、設計書 2.2）

    /// 確認を出す必要がある（未確認のまま、まだ確認を出していない）
    private(set) var needsTrustDecision = false
    /// 確認のシート（初めて開くときか、信頼済みに切り替えるとき）を出している
    private(set) var isPresentingTrustPrompt = false
    private var trustObservation: Task<Void, Never>?
    /// 保留したターンの差分のタブを戻す（T70。M12）。リポジトリを読み終えるのを待つ
    private(set) var turnChangeRestoration: Task<Void, Never>?
    /// サブタイトル（現在のブランチ）の購読（T41。`+SourceControl`）
    var subtitleObservation: Task<Void, Never>?
    /// 選択中のタブが差分のタブかの購読（T43。`+Diff`）
    var diffTabObservation: Task<Void, Never>?
    /// ツールバーの Git の項目の購読（T48。`+SourceControl`）
    var sourceControlObservation: Task<Void, Never>?
    /// 実行中のブランチとリモートの操作（T48。シートの途中を含む）。同時に 2 つ始めない
    var sourceControlTask: Task<Void, Never>? {
        didSet { updateSourceControlItems() }
    }
    /// ブランチピッカーのメニューを開いている（T48）
    var isBranchMenuOpen = false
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
        observeBranchForSubtitle()
        observeSourceControl()
        observeSelectedDiffTab()
        observeEditProposals()
        observeAgentToolbarStatus()
        restorePendingTurnChanges()
    }

    /// 保留したターンの差分のタブ（T70。設計 2.5、M12）を、リポジトリの状態が定まったら（読み終えた、リポジトリでない、
    /// 制限モード、使えない）戻す。参照を確かめられないものは捨てる
    private func restorePendingTurnChanges() {
        guard turnChangeRestoration == nil, session.documents.hasPendingTurnChanges else { return }
        let session = session
        turnChangeRestoration = Task {
            for await isSettled in Observations({ Self.isSettled(session.repository.state) }) where isSettled {
                await session.documents.restorePendingTurnChanges()
                return
            }
        }
    }

    private static func isSettled(_ state: RepositoryState) -> Bool {
        switch state {
        case .unchecked, .loading: false
        case .notRepository, .restricted, .unavailable, .loaded: true
        }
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
        updateAgentDetection()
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

    /// ファイル > フォルダの信頼を取り消す… の受け手（T34。設計書 2.2）。確認してから、記録を消して制限モードにする。
    ///
    /// git の状態の読み取りは、リポジトリの状態のモデルが信頼の変化を受けて止める
    @objc func revokeWorkspaceTrust(_ sender: Any?) {
        guard canRevokeTrust, case .ask(_, let prompter) = trustPolicy, let window else { return }
        isPresentingTrustPrompt = true
        let folderName = window.title
        let interruptsAgent = isAgentWorking
        trustRevocation = Task {
            let confirmed = await prompter.confirmRevoke(folderName: folderName, interruptsAgent: interruptsAgent, on: window)
            isPresentingTrustPrompt = false
            guard confirmed else { return }
            do {
                try await session.revokeTrust()
            } catch {
                // 記録を消せなくても、このウィンドウは制限モードになっている。次に開くときは信頼済みのまま開く
                Self.trustLogger.error("Could not remove the trust decision: \(String(describing: error), privacy: .private)")
            }
            // 制限モードではエージェントのセッションを動かさない（T76。WS-07）。作業中かどうかによらず閉じる
            await stopAgentSession()?.value
        }
    }

    /// 動いている信頼の取り消し（確認から、エージェントのセッションを閉じ終えるまで。テストで終わりを待つ）
    private(set) var trustRevocation: Task<Void, Never>?

    /// 信頼を取り消せるか（信頼済みで、確認のシートを出していない）
    var canRevokeTrust: Bool {
        session.isTrusted && !isPresentingTrustPrompt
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
        // 閉じるとメインでなくなるが、確認で「保存しない」を選んだ文書を自動保存で書かない（T13）
        hasClosedWindow = true
        recordCurrentState()
        expandedPathsObservation?.cancel()
        expandedPathsObservation = nil
        openDocumentsObservation?.cancel()
        openDocumentsObservation = nil
        editedObservation?.cancel()
        editedObservation = nil
        editorTabs.stopObserving()
        trustObservation?.cancel()
        trustObservation = nil
        turnChangeRestoration?.cancel()
        turnChangeRestoration = nil
        subtitleObservation?.cancel()
        subtitleObservation = nil
        diffTabObservation?.cancel()
        diffTabObservation = nil
        sourceControlObservation?.cancel()
        sourceControlObservation = nil
        quickOpenController?.dismiss(restoringFocus: false)
        agentCommandTask?.cancel()
        proposalObservation?.cancel()
        proposalObservation = nil
        agentToolbarObservation?.cancel()
        agentToolbarObservation = nil
        // CLI を終えるのを待たずに閉じる。終わるまでの待ちは WorkspaceWindowManager が持つ（T76）
        agentClosing = closeAgentArea()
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

    /// 同じアプリの別のウィンドウや、別のアプリへ移った（T13、ED-08）
    func windowDidResignMain(_ notification: Notification) {
        requestAutosave()
    }
}

extension WorkspaceWindowController: NSMenuItemValidation {
    /// 表示 > ナビゲータ の項目に、選んでいるナビゲータの印を付ける。項目はいつも有効
    private func checkNavigatorItem(_ menuItem: NSMenuItem, _ id: NavigatorID) -> Bool {
        let navigator = splitViewController.navigatorViewController
        menuItem.state = !splitViewController.navigatorItem.isCollapsed && navigator.selectedNavigatorID == id ? .on : .off
        return true
    }

    /// ファイル > フォルダを信頼… は、制限モード（未確認を含む）のときだけ有効。フォルダの信頼を取り消す… は信頼済みのときだけ。タブを移るコマンドはタブが 2 つ以上のときだけ。
    /// 行へ移動と検索の項目は選択中のタブがエディタを出しているときだけ（T19。検索の項目はさらにエディタの標準の検証に従う）。
    /// 保存は選択中のタブがテキストのとき、すべてを保存は未保存の文書があるときだけ（T12）。
    /// 新規ファイル・新規フォルダ（フォーカスがツリーの外のとき）は、このウィンドウがキーで、ファイル操作を始められるときだけ（T14）
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(trustWorkspace(_:)):
            canSwitchToTrusted
        case #selector(revokeWorkspaceTrust(_:)):
            canRevokeTrust
        case #selector(selectNextEditorTab(_:)), #selector(selectPreviousEditorTab(_:)):
            canSwitchEditorTabs
        case #selector(jumpToLine(_:)):
            canJumpToLine
        case #selector(performTextFinderAction(_:)):
            validateTextFinderItem(menuItem)
        case #selector(saveDocument(_:)):
            canSaveSelectedDocument
        case #selector(saveAllEditorDocuments(_:)):
            hasUnsavedDocuments
        case #selector(createFile(_:)), #selector(createFolder(_:)):
            canCreateFileItem(keyWindow: NSApp.keyWindow)
        case #selector(createGitRepository(_:)):
            canCreateGitRepository
        case #selector(showCommitMessage(_:)):
            canShowCommitMessage
        case #selector(fetchFromRemote(_:)), #selector(pullFromRemote(_:)), #selector(pushToRemote(_:)),
             #selector(forcePushToRemote(_:)), #selector(createNewBranch(_:)), #selector(switchToBranch(_:)):
            validateSourceControlItem(menuItem)
        case #selector(cancelRemoteOperation(_:)):
            canCancelRemoteOperation
        case #selector(continueInProgressOperation(_:)), #selector(skipInProgressOperation(_:)), #selector(abortInProgressOperation(_:)):
            validateOperationItem(menuItem)
        case #selector(showFileNavigator(_:)):
            checkNavigatorItem(menuItem, .files)
        case #selector(showChangesNavigator(_:)):
            checkNavigatorItem(menuItem, .changes)
        case #selector(DiffViewController.toggleDiffLayout(_:)):
            validateDiffLayoutItem(menuItem)
        case #selector(showNextChange(_:)):
            canMoveToChange(.next)
        case #selector(showPreviousChange(_:)):
            canMoveToChange(.previous)
        case #selector(showNextChangedFile(_:)):
            canMoveToChangedFile(.next)
        case #selector(showPreviousChangedFile(_:)):
            canMoveToChangedFile(.previous)
        case #selector(startNewAgentSession(_:)), #selector(resumeAgentSession(_:)):
            canStartNewAgentSession
        case #selector(stopAgentTurn(_:)):
            agentPanel.model.state.canStop
        case #selector(allowAgentPermissionOnce(_:)), #selector(denyAgentPermission(_:)):
            agentPanel.model.pendingPermissionRequest != nil
        case #selector(allowAgentPermissionAlways(_:)):
            agentPanel.model.pendingPermissionRequest.map { PermissionChoice.choices(for: $0).contains(.allowAlways) } ?? false
        case #selector(addSelectionToAgent(_:)):
            canAddReferencesToAgent && agentSelectionReference != nil
        case #selector(addReviewComment(_:)):
            canAddReviewComment
        default:
            true
        }
    }
}
