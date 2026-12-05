import AgentKit
import AppKit
import WorkspaceKit

/// ターンの終わりと権限要求の通知の受け手（設計書 6.4）。通知センターとツールバーへの知らせは T74 で足す
final class AgentTurnNotifier: TurnNotifying {
    func turnDidEnd(_ summary: TurnSummary) {}
    func permissionRequested(_ request: PermissionRequest) {}
}

/// エージェントの領域とインスペクタの対話パネル（T64。仕様 4.6、AG-01、WS-05、WS-07。設計書 2.2、2.3）
extension WorkspaceWindowController {
    /// ウィンドウのエージェントの領域を作る。ホストがエージェントを持たなければ nil
    static func makeAgentArea(session: WorkspaceSession, hosting: (any AgentHosting)?, stateDirectory: URL) -> AgentArea? {
        guard let hosting else { return nil }
        let notifier = AgentTurnNotifier()
        return AgentArea(environment: AgentAreaEnvironment(
            hosting: hosting,
            isTrusted: { session.isTrusted },
            store: AgentSessionStore(directoryURL: stateDirectory),
            turnEnvironment: {
                TurnEnvironment(
                    isTrusted: { session.isTrusted },
                    snapshots: { session.repository.snapshotStore },
                    documents: session.documents,
                    // 送る前の保存の設定は T75 で足す。それまでは常に保存する（既定でオン。設計書 7.1）
                    savesBeforeAgentMessage: { true },
                    askAboutUnsavedDocuments: { _ in .saveAndSend },
                    notifier: notifier
                )
            }
        ))
    }

    /// 対話パネルのモデルを作る
    static func makeAgentPanelModel(session: WorkspaceSession, area: AgentArea?, hosting: (any AgentHosting)?) -> AgentPanelModel {
        AgentPanelModel(
            area: area,
            hosting: hosting,
            isTrusted: { session.isTrusted },
            isRepository: {
                switch session.repository.state {
                case .notRepository: false
                case .loaded: true
                case .unchecked, .restricted, .unavailable, .loading: nil
                }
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
    /// 返した Task が持つ。終了の流れでの扱いは T76
    @discardableResult
    func closeAgentArea() -> Task<Void, Never>? {
        agentStateObservation?.cancel()
        agentStateObservation = nil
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

    /// インスペクタを畳んでいれば開く
    func showAgentPanel() {
        guard let inspector = splitViewController.inspectorItem, inspector.isCollapsed else { return }
        inspector.animator().isCollapsed = false
    }
}
