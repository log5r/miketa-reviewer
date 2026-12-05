import AgentKit
import AppKit
import WorkspaceKit

/// エージェントの領域とインスペクタの対話パネル（T64。仕様 4.6、AG-01、WS-05、WS-07。設計書 2.2、2.3）
extension WorkspaceWindowController {
    /// ウィンドウのエージェントの領域を作る。ホストがエージェントを持たなければ nil
    /// - Parameters:
    ///   - notifier: ターンの終わりと権限要求の通知の受け手（T74）
    ///   - settings: 送る前の保存と既定の権限モード（T75）。送るたび、開始と再開のたびに読む
    ///   - unsavedSendPrompt: 送る前の保存を切っていて未保存の文書があるときの確認（T75）
    static func makeAgentArea(
        session: WorkspaceSession,
        hosting: (any AgentHosting)?,
        stateDirectory: URL,
        notifier: AgentTurnNotifier,
        settings: AppSettings,
        unsavedSendPrompt: UnsavedSendPrompt
    ) -> AgentArea? {
        guard let hosting else { return nil }
        return AgentArea(environment: AgentAreaEnvironment(
            hosting: hosting,
            isTrusted: { session.isTrusted },
            store: AgentSessionStore(directoryURL: stateDirectory),
            turnEnvironment: {
                TurnEnvironment(
                    isTrusted: { session.isTrusted },
                    snapshots: { session.repository.snapshotStore },
                    documents: session.documents,
                    savesBeforeAgentMessage: { settings.autosavesBeforeAgentMessage },
                    askAboutUnsavedDocuments: { paths in await unsavedSendPrompt.ask(paths) },
                    notifier: notifier
                )
            },
            defaultMode: { settings.agentDefaultMode.modeID }
        ))
    }

    /// 対話パネルのモデルを作る
    static func makeAgentPanelModel(session: WorkspaceSession, area: AgentArea?, hosting: (any AgentHosting)?) -> AgentPanelModel {
        let documents = session.documents
        return AgentPanelModel(
            area: area,
            hosting: hosting,
            isTrusted: { session.isTrusted },
            isRepository: {
                switch session.repository.state {
                case .notRepository: false
                case .loaded: true
                case .unchecked, .restricted, .unavailable, .loading: nil
                }
            },
            editProposals: EditProposalSource(resolver: FileLocationResolver(rootURL: session.rootURL)) { proposal in
                try await documents.editProposalContent(proposal)
            },
            sessionChanges: { start, end in
                guard let reader = documents.turnChangeReader else { throw RepositoryError.notAvailable }
                return try await reader.turnChanges(from: start, to: end)
            }
        )
    }

    // MARK: - 復元と保存（WS-05。設計書 7.2）

    /// 保存したセッションを戻し（記録を読んで会話を出す。CLI は起動しない）、以後の変化を保存する
    func restoreAgentArea() async {
        guard let agentArea else { return }
        await agentArea.restore(stateKeeper.windowState.agent)
        agentStateObservation = Task { [weak self] in
            for await state in Observations({ agentArea.state }) {
                guard let self else { return }
                self.stateKeeper.update { $0.agent = state }
            }
        }
        updateAgentDetection()
    }

    /// 信頼済みで、インスペクタを出していれば、CLI を探す（まだ探していなければ）。ウィンドウを開くたびに
    /// 隠れたパネルのために CLI を起動しない
    func updateAgentDetection() {
        guard session.isTrusted, let inspector = splitViewController.inspectorItem, !inspector.isCollapsed else { return }
        agentPanel.model.detectIfNeeded()
    }

    /// エージェントのセッションを閉じる（ウィンドウを閉じるとき）。CLI を終え、記録を書き終えるまでの待ちは
    /// 返した Task が持つ。状態の購読も止める
    @discardableResult
    func closeAgentArea() -> Task<Void, Never>? {
        agentStateObservation?.cancel()
        agentStateObservation = nil
        return stopAgentSession()
    }

    /// エージェントが作業中か（T76。開始、再開、ターン。送信の最中と権限待ちを含む）。閉じる・終了する・信頼を取り消す前に確かめる
    var isAgentWorking: Bool {
        agentArea != nil && agentPanel.model.state.isBusy
    }

    /// エージェントのセッションを閉じる（T76。終了の流れと信頼の取り消し）。ウィンドウは開いたままなので、状態の購読は止めない
    /// （セッションの参照は残り、次に送ると再開する）。CLI を終え、記録を書き終えるまでの待ちは返した Task が持つ
    @discardableResult
    func stopAgentSession() -> Task<Void, Never>? {
        guard let agentArea else { return nil }
        return Task { await agentArea.close() }
    }

    // MARK: - コマンド

    /// エージェント > 新しいセッション（⌃⌘N）。インスペクタを出し、CLI を探してから、新しいセッションを始める。
    /// 今のセッションは閉じる（会話の記録は残る）
    @objc func startNewAgentSession(_ sender: Any?) {
        guard canStartNewAgentSession else { return }
        showAgentPanel()
        let model = agentPanel.model
        agentCommandTask = Task { [weak self] in
            model.detectIfNeeded()
            await model.waitForDetection()
            // 探している間にウィンドウを閉じたら（Task を取り消したら）、閉じた後にセッションを始めない
            guard !Task.isCancelled else { return }
            await model.startNewSession()
            self?.agentPanel.focusInput()
        }
    }

    /// 新しいセッションを始められるか（信頼済みで、エージェントがあり、開始・再開の最中でない）
    var canStartNewAgentSession: Bool {
        guard session.isTrusted, let agentArea, agentPanel.model.state.banner != .unavailable else { return false }
        return !agentArea.isStarting && agentArea.session?.status != .resuming
    }

    /// エージェント > セッションを再開…（⌃⌘O。AG-10、T69）。一覧のシートで選んだセッションを開き、インスペクタを出して
    /// 入力欄にフォーカスを移す。CLI は次に送るときに再開する
    @objc func resumeAgentSession(_ sender: Any?) {
        guard canStartNewAgentSession, let agentArea else { return }
        let model = agentPanel.model
        let current = agentArea.session?.reference
        let chooseSession = chooseAgentSession
        // 選んでいる間に CLI を探しておく（インスペクタを畳んでいると、まだ探していない）
        model.detectIfNeeded()
        agentCommandTask = Task { [weak self] in
            guard let item = await chooseSession(self?.window, current, { await model.listSessions() }),
                  !Task.isCancelled, let self else { return }
            self.showAgentPanel()
            // 探し終えるまでは開けない（開始・再開と同じく、検出の後に開く）
            await model.waitForDetection()
            guard !Task.isCancelled else { return }
            if await model.openSession(item) {
                self.agentPanel.focusInput()
            }
        }
    }

    /// エージェント > 停止（⌘.。AG-03、T66）。ターンを止める
    @objc func stopAgentTurn(_ sender: Any?) {
        agentPanel.stopTurn(sender)
    }

    // MARK: - 権限要求（AG-06。T67）

    /// エージェント > 今回だけ許可（⌃⌘Y）。応答を待っている最初の権限要求に応える
    @objc func allowAgentPermissionOnce(_ sender: Any?) {
        showAgentPanel()
        agentPanel.respondToPendingPermission(.allowOnce)
    }

    /// エージェント > 常に許可（⌃⌥⌘Y）。範囲はセッションの間（M9）
    @objc func allowAgentPermissionAlways(_ sender: Any?) {
        showAgentPanel()
        agentPanel.respondToPendingPermission(.allowAlways)
    }

    /// エージェント > 拒否…（⌃⌘⌫）。理由を尋ねてから応える
    @objc func denyAgentPermission(_ sender: Any?) {
        showAgentPanel()
        agentPanel.respondToPendingPermission(.deny)
    }

    // MARK: - 編集の提案（AG-07。T68）

    /// 応答を待っている権限要求が片付いたら、その提案のタブを閉じる。購読はウィンドウを閉じるときに止める
    func observeEditProposals() {
        guard proposalObservation == nil else { return }
        let model = agentPanel.model
        let documents = session.documents
        proposalObservation = Task {
            for await pending in Observations({ model.pendingPermissionRequestIDs }) {
                documents.closeProposals(keeping: pending)
            }
        }
    }

    /// 選択中のタブの編集の提案
    var selectedEditProposal: EditProposal? {
        editorTabs.selectedDiffTabViewController?.document.proposal
    }

    /// 提案のタブの「承認」
    @objc func approveEditProposal(_ sender: Any?) {
        guard let proposal = selectedEditProposal else { return }
        agentPanel.respondToProposal(proposal.requestID, with: .allowOnce)
    }

    /// 提案のタブの「拒否…」。行と同じく理由を尋ねる
    @objc func denyEditProposal(_ sender: Any?) {
        guard let proposal = selectedEditProposal else { return }
        agentPanel.respondToProposal(proposal.requestID, with: .deny)
    }

    /// 提案のタブの「編集して承認…」（M10）
    @objc func reviseEditProposal(_ sender: Any?) {
        guard let proposal = selectedEditProposal else { return }
        agentPanel.reviseAndApproveProposal(proposal.requestID)
    }

    // MARK: - 参照の添付（AG-05、FT-07、DF-16。T66）

    /// 入力欄に参照を入れられるか（信頼済みで、エージェントがある）
    var canAddReferencesToAgent: Bool {
        session.isTrusted && agentArea != nil && agentPanel.model.state.banner != .unavailable
    }

    /// エージェント > 選択範囲をエージェントに追加（⌃⌘A）。選択中のエディタか差分の選択範囲を参照として入力欄に入れる
    @objc func addSelectionToAgent(_ sender: Any?) {
        guard canAddReferencesToAgent, let reference = agentSelectionReference else {
            NSSound.beep()
            return
        }
        addReferencesToAgent([reference])
    }

    /// 参照をパネルの入力欄に入れる。インスペクタを畳んでいれば開く（ツリーのコンテキストメニューからも呼ぶ）
    func addReferencesToAgent(_ references: [FileReference]) {
        guard canAddReferencesToAgent, !references.isEmpty else { return }
        showAgentPanel()
        agentPanel.addReferences(references)
    }

    /// ツリーの項目を参照として入力欄に入れる（FT-07）
    func addReferencesToAgent(paths: [WorkspacePath]) {
        guard let mentions = agentPanel.mentions else { return }
        addReferencesToAgent(paths.compactMap { mentions.reference(for: $0) })
    }

    /// 選択中のタブの選択範囲の参照。エディタは選択した行（選択がなければファイル全体）、差分は選択した行（行の選択がなければ文字の選択にかかる行）の
    /// 新しい側の行番号（新しい側の行がなければファイル全体）。ワークスペースの外の差分のタブは nil
    var agentSelectionReference: FileReference? {
        guard let window, window.attachedSheet == nil, let mentions = agentPanel.mentions else { return nil }
        if let textView = selectedEditorTextView, let document = editorTabs.selectedDocumentViewController?.document,
           let lineIndex = textView.document?.lineIndex {
            return mentions.reference(for: document.path, lines: AgentSelectionLines.lines(of: textView.selectedRange(), in: lineIndex))
        }
        if let diffTab = editorTabs.selectedDiffTabViewController, case .workspace(let path)? = diffTab.document.diffLocation {
            let rows = diffTab.visibleDiffViewController?.referencedDiffRows ?? []
            return mentions.reference(for: path, lines: AgentSelectionLines.lines(ofNewSideOf: rows))
        }
        return nil
    }

    // MARK: - ツールバーの項目（T74）

    /// ツールバーのエージェントの項目に、パネルの状態を当て続ける。購読はウィンドウを閉じるときに止める
    func observeAgentToolbarStatus() {
        guard agentToolbarObservation == nil else { return }
        let model = agentPanel.model
        let toolbar = toolbar
        agentToolbarObservation = Task {
            for await status in Observations({
                AgentToolbarStatus.make(
                    state: model.state, hasSession: model.area?.session != nil,
                    hasPendingPermission: model.pendingPermissionRequest != nil
                )
            }) {
                toolbar.applyAgentStatus(status)
            }
        }
    }

    /// ツールバーのエージェントの項目を押した。インスペクタを出し、入力欄にフォーカスを移す
    @objc func showAgentPanelFromToolbar(_ sender: Any?) {
        showAgentPanel()
        updateAgentDetection()
        agentPanel.focusInput()
    }

    /// インスペクタを畳んでいれば開く
    func showAgentPanel() {
        guard let inspector = splitViewController.inspectorItem, inspector.isCollapsed else { return }
        inspector.animator().isCollapsed = false
    }
}

/// エージェントの入力欄に参照を入れられるウィンドウ（ファイルツリーのコンテキストメニューから使う。FT-07）
@MainActor
protocol AgentReferenceReceiving: AnyObject {
    /// 参照を入れられるか（信頼済みで、エージェントがある）
    var canAddReferencesToAgent: Bool { get }
    /// ワークスペースのパスを参照として入れる（ないものは除く）
    func addReferencesToAgent(paths: [WorkspacePath])
}

extension WorkspaceWindowController: AgentReferenceReceiving {}

/// 送る前の未保存の確認（T75。計画 3 の M7。設計書 2.3 の「一般」のペイン）。ウィンドウのシートで出す。
/// ウィンドウがなければ送らない
@MainActor
final class UnsavedSendPrompt {
    let prompter: any UnsavedChangesPrompting
    weak var window: NSWindow?

    init(prompter: any UnsavedChangesPrompting) {
        self.prompter = prompter
    }

    func ask(_ paths: [WorkspacePath]) async -> UnsavedDocumentsChoice {
        guard let window else { return .cancel }
        return await prompter.askToSendWithUnsavedChanges(fileNames: paths.map(\.name), on: window)
    }
}
