import AppKit
import LocalHost
import WorkspaceKit
import os

/// フォルダとワークスペースのウィンドウを 1 対 1 に保つ（WS-01、WS-02。設計書 2.2）。
///
/// 同じフォルダを開こうとしたら、新しいウィンドウを作らずに既存のウィンドウを前面に出す。
/// 同じフォルダかどうかは、シンボリックリンクを解決したうえで `fileResourceIdentifierKey` で比べる。
///
/// ウィンドウごとに状態の読み書き（`WorkspaceStateKeeper`）を作り、状態を読んでレイアウトを当ててから出す（WS-05）。
/// 信頼の記録も出す前に読み、記録がなければ出した後に確認する（WS-07。設計書 2.2）。どの入口から開いても
/// `openWorkspace(at:)` か `restoreWorkspace(at:)` を通るので、確認を省く経路はない。
final class WorkspaceWindowManager {
    /// 管理しているウィンドウ（開いた順）
    private(set) var windowControllers: [WorkspaceWindowController] = []
    /// 状態の保存先（設計書 7.1、7.2）
    let stateStorage: StateStorage
    /// 信頼の扱い（WS-07、設計書 2.2）
    let trustPolicy: WorkspaceTrustPolicy
    /// エディタが使う設定（`AppServices.settings`）
    let settings: AppSettings
    /// `openWorkspace(at:)` でフォルダを開いた（既に開いていたウィンドウを前面に出したときも）後に呼ばれる。
    /// `AppDelegate` が最近のフォルダへの記録とウェルカムウィンドウを閉じるのに使う（設計書 2.2）。
    /// AppKit の復元（`restoreWorkspace(at:)`）では呼ばない。ウィンドウを前面に出した後、信頼の確認（T05）より前に
    /// 呼ぶので、ウェルカムウィンドウが閉じてから確認のシートが出る
    var onDidOpenWorkspace: (@MainActor (WorkspaceWindowController) -> Void)?

    /// ウィンドウを前面に出す処理。テストでは画面に出さない処理に差し替える
    private let presentWindow: @MainActor (WorkspaceWindowController) -> Void
    /// ファイルのコマンド（パスのコピー、Finder に表示）が使うシステムとのやりとり。各ウィンドウに渡す
    private let fileCommands: FileCommandEnvironment
    /// ゴミ箱に入れる操作で、ユーザーのゴミ箱の代わりに移すディレクトリ（UI テスト。設計書 10.2）。nil ならゴミ箱
    private let trashDirectory: URL?
    /// ホストが git を実行するための設定（T34。設計書 3.5）。nil なら git を使わない（ユニットテストのマネージャ）
    private let git: LocalGitConfiguration?
    /// ホストがエージェントの CLI を起動するための設定（T64。設計書 6.7）。nil ならエージェントを使わない（ユニットテストのマネージャ）
    private let agents: LocalAgentConfiguration?
    /// 保存と閉じるときの確認（T12）。各ウィンドウに渡し、終了の前の確認にも使う。テストでは画面に出さない偽物に差し替える
    let unsavedChangesPrompter: any UnsavedChangesPrompting
    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.workspace")
    /// 次のウィンドウの左上を置く位置
    private var cascadePoint = NSPoint.zero
    /// 閉じたウィンドウの、終わっていない状態の保存
    private var closingSaves: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// 閉じたウィンドウの、終わっていないエージェントのセッションを閉じる処理（T76）
    private var closingAgents: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// エージェントが作業中のときに閉じる・終了する前に確かめる部品（T76）。各ウィンドウに渡し、終了の前の確認にも使う
    let agentStopPrompter: any AgentStopPrompting
    /// エージェントのプロバイダを得る口。nil ならセッションのホストを使う（テストで差し替える）
    private let agentHosting: (any AgentHosting)?
    /// git の実行ファイルの設定の購読（T52）
    private var gitPathObservation: Task<Void, Never>?
    /// `claude` の実行ファイルの設定の購読（T75）
    private var claudePathObservation: Task<Void, Never>?
    /// エージェントのターンの終わりと権限要求を知らせる先（T74。アプリ全体で 1 つ）
    let attention: AgentAttentionCenter?

    init(
        stateStorage: StateStorage,
        trustPolicy: WorkspaceTrustPolicy,
        settings: AppSettings,
        fileCommands: FileCommandEnvironment = .live(),
        trashDirectory: URL? = nil,
        git: LocalGitConfiguration? = nil,
        agents: LocalAgentConfiguration? = nil,
        unsavedChangesPrompter: any UnsavedChangesPrompting = UnsavedChangesAlert(),
        attention: AgentAttentionCenter? = nil,
        agentStopPrompter: any AgentStopPrompting = AgentStopAlert(),
        agentHosting: (any AgentHosting)? = nil,
        presentWindow: @escaping @MainActor (WorkspaceWindowController) -> Void = WorkspaceWindowManager.showWindow
    ) {
        self.attention = attention
        self.agentStopPrompter = agentStopPrompter
        self.agentHosting = agentHosting
        self.stateStorage = stateStorage
        self.trustPolicy = trustPolicy
        self.settings = settings
        self.fileCommands = fileCommands
        self.trashDirectory = trashDirectory
        self.git = git
        self.agents = agents
        self.unsavedChangesPrompter = unsavedChangesPrompter
        self.presentWindow = presentWindow
        observeGitExecutablePath()
        observeClaudeExecutablePath()
    }

    isolated deinit {
        gitPathObservation?.cancel()
        claudePathObservation?.cancel()
    }

    /// `claude` の実行ファイルの設定（SET-06）が変わったら、すでに探した対話パネルを探し直す（T75。設計書 2.3）。
    /// 動いているセッションはそのまま使い、次の開始と再開から新しいパスで起動する
    private func observeClaudeExecutablePath() {
        let settings = settings
        claudePathObservation = Task { [weak self] in
            var isFirst = true
            for await _ in Observations({ settings.claudeExecutablePath }) {
                guard let self else { return }
                if isFirst {
                    isFirst = false
                    continue
                }
                self.redetectAgents()
            }
        }
    }

    /// 探した対話パネルを探し直す（`claude` のパスの購読と、設定のシェル環境の再取得から。テストからも呼ぶ）
    func redetectAgents() {
        for controller in windowControllers where controller.agentPanel.model.detection != .notStarted {
            controller.agentPanel.model.detect()
        }
    }

    /// git の実行ファイルの設定（SET-05）が変わったら、開いているワークスペースのリポジトリを開き直す（T52。設計書 2.3）。
    /// ホストは開くたびに設定を読むので、開き直すと新しいパスで探す。購読は最初の値も受けるので、それは飛ばす
    private func observeGitExecutablePath() {
        let settings = settings
        gitPathObservation = Task { [weak self] in
            var isFirst = true
            for await _ in Observations({ settings.gitExecutablePath }) {
                guard let self else { return }
                if isFirst {
                    isFirst = false
                    continue
                }
                self.gitExecutableDidChange()
            }
        }
    }

    /// 開いているワークスペースのリポジトリを開き直す（購読から。テストからも呼ぶ）
    func gitExecutableDidChange() {
        for controller in windowControllers {
            controller.session.repository.reopen()
        }
    }

    /// `url` のフォルダのウィンドウを返す。開いていなければ作る。どちらの場合もウィンドウを前面に出す。
    ///
    /// 新しいウィンドウは、状態を読んでレイアウトを当ててから出す。同じフォルダの判定とウィンドウの登録は
    /// 最初の待ちの前に済ませるので、読み込みの間に同じフォルダを開いても、ウィンドウは 1 つのまま。
    /// 信頼の記録がなければ、出した後に確認をシートで出す（確認中に開き直しても 2 つ目は出さない）。
    ///
    /// - Throws: `WorkspaceFolder.ResolutionError`（フォルダでない、存在しない、ファイル URL でない）
    @discardableResult
    func openWorkspace(at url: URL) async throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let controller = try windowController(forOpening: url)
        await controller.prepare()
        presentWindow(controller)
        onDidOpenWorkspace?(controller)
        controller.requestTrustDecisionIfNeeded()
        return controller
    }

    /// AppKit の復元（`WorkspaceWindowRestoration`）から呼ぶ。状態を当てたウィンドウを返し、前面には出さない
    /// （AppKit が出す。しまってあったウィンドウは出さない）。信頼の記録がなければ、ウィンドウが画面に出たときに確認する。
    func restoreWorkspace(at url: URL) async throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let controller = try windowController(forOpening: url)
        await controller.prepare()
        controller.requestTrustDecisionIfNeeded()
        return controller
    }

    /// `url` のフォルダのウィンドウ。開いていなければ作って登録する（まだ出さない）
    private func windowController(forOpening url: URL) throws(WorkspaceFolder.ResolutionError) -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: url)
        if let existing = windowController(for: folder.identity) {
            return existing
        }
        let host: LocalWorkspaceHost
        do {
            host = try LocalWorkspaceHost(
                folder: folder.url,
                trashDirectory: trashDirectory,
                git: git,
                snapshotExcludeFile: stateStorage.snapshotExcludeFileURL(for: folder.workspaceID),
                agents: agents
            )
        } catch {
            // 解決した直後に消えたか、アクセスできなくなった
            throw .unreachable(url)
        }
        // 信頼の記録は正規化パス（WorkspaceID）で照合する（設計書 7.3）
        let trustBinding: WorkspaceTrustBinding? = switch trustPolicy {
        case .ask(let store, _): WorkspaceTrustBinding(store: store, workspaceID: folder.workspaceID)
        case .assumeTrusted: nil
        }
        let session = WorkspaceSession(rootURL: folder.url, host: host, trust: trustBinding)
        let controller = WorkspaceWindowController(
            session: session,
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: stateStorage, workspaceID: folder.workspaceID),
            trustPolicy: trustPolicy,
            settings: settings,
            fileCommands: fileCommands,
            unsavedChangesPrompter: unsavedChangesPrompter,
            agentHosting: agentHosting,
            attention: attention,
            agentStopPrompter: agentStopPrompter
        )
        controller.onClose = { [weak self] closed in
            self?.windowDidClose(closed)
        }
        controller.suspendsAutosave = { [weak self] in
            self?.isTerminating ?? false
        }
        position(controller.window)
        windowControllers.append(controller)
        // 監視を始めてからルートを読む
        session.start()
        logger.info("Opened workspace \(folder.url.path(percentEncoded: false), privacy: .private)")
        return controller
    }

    /// ワークスペースの識別子（`WorkspaceID.hexDigest`。通知の `userInfo`）のウィンドウ（T74）
    func windowController(forWorkspaceID hexDigest: String) -> WorkspaceWindowController? {
        windowControllers.first { $0.stateKeeper.workspaceID.hexDigest == hexDigest }
    }

    /// 管理から外し、始まった状態の保存を終わるまで持つ
    private func windowDidClose(_ controller: WorkspaceWindowController) {
        windowControllers.removeAll { $0 === controller }
        // 監視と読み込みを止める（設計 2.5）
        controller.session.close()
        let key = ObjectIdentifier(controller)
        let keeper = controller.stateKeeper
        closingSaves[key] = Task { [weak self] in
            await keeper.flush()
            self?.closingSaves[key] = nil
        }
        if let agentClosing = controller.agentClosing {
            closingAgents[key] = Task { [weak self] in
                await agentClosing.value
                self?.closingAgents[key] = nil
            }
        }
    }

    /// 終了の前に、エージェントを終える確認を出す（終了の段階 `stop-agents`。T76、設計書 2.2）。終了してよければ true。
    ///
    /// 作業中のウィンドウがなければ確かめない。1 つならそのウィンドウを前に出してシート、2 つ以上ならアプリのモーダルで確かめる。
    /// 閉じる確認の最中なら、確認を重ねずに終了をやめる
    func confirmStoppingAgentsBeforeTermination() async -> Bool {
        let working = windowControllers.filter(\.isAgentWorking)
        guard !working.isEmpty else { return true }
        guard !windowControllers.contains(where: \.isClosingWithReview) else { return false }
        if working.count == 1, let controller = working.first {
            presentWindow(controller)
            return await agentStopPrompter.confirmStop(.quitting(count: 1), on: controller.window)
        }
        return await agentStopPrompter.confirmStop(.quitting(count: working.count), on: nil)
    }

    /// 開いているウィンドウと閉じたばかりのウィンドウのエージェントのセッションをすべて閉じ、終わるまで待つ（終了時。T76）。
    /// 開いているウィンドウの状態の購読は止めない（終了の流れがやり直しになっても、次に送ると再開する）
    func stopAllAgentSessions() async {
        let stopping = windowControllers.compactMap { $0.stopAgentSession() } + Array(closingAgents.values)
        for task in stopping {
            await task.value
        }
    }

    /// 開いているウィンドウと閉じたばかりのウィンドウの状態をすべて書き、終わるまで待つ（終了時。設計書 2.2）
    func saveAllWorkspaceStates() async {
        windowControllers.forEach { $0.recordCurrentState() }
        let keepers = windowControllers.map(\.stateKeeper)
        keepers.forEach { $0.saveNow() }
        for keeper in keepers {
            await keeper.flush()
        }
        for save in Array(closingSaves.values) {
            await save.value
        }
    }

    /// 1 回の終了の流れの間に「保存しない」「変更内容を破棄」を選んだ文書の版（流れのやり直しで尋ね直さない）
    private var terminationDiscards: WorkspaceWindowController.DiscardedRevisions = [:]

    private var reviewedDrafts: [ObjectIdentifier: [ReviewComment]] = [:]

    /// 終了の流れの最中か（`beginTerminationReview()` から `endTerminationReview()` まで）。最中は自動保存しない（T13）
    private(set) var isTerminating = false

    /// 終了の流れを始める（`applicationShouldTerminate`）。前の流れで「保存しない」を選んだ記録を消す
    func beginTerminationReview() {
        terminationDiscards = [:]
        reviewedDrafts = [:]
        isTerminating = true
    }

    /// 終了しなかった（キャンセル、保存の失敗）。自動保存を戻す
    func endTerminationReview() {
        isTerminating = false
        reviewedDrafts = [:]
    }

    /// アプリが非アクティブになった（`applicationDidResignActive`）。すべてのウィンドウの未保存の文書を自動保存する（T13、ED-08）
    func autosaveAllWindows() {
        for controller in windowControllers {
            controller.requestAutosave()
        }
    }

    /// 終了を許す直前の確かめ（`TerminationFlow.isReadyToTerminate`）。確かめていない未保存の文書か、進行中の保存がある。
    /// 確認の後の段階（状態の保存など）の間に編集されたら真になり、終了の流れは確認からやり直す
    var hasUnreviewedChangesBeforeTermination: Bool {
        windowControllers.contains { controller in
            hasUnreviewedDrafts(in: controller) || controller.session.documents.documents.contains(where: \.isSaving)
                || !controller.unreviewedUnsavedDocuments(excluding: terminationDiscards).isEmpty
        }
    }

    private func hasUnreviewedDrafts(in controller: WorkspaceWindowController) -> Bool {
        let drafts = controller.session.reviewComments.drafts
        return !drafts.isEmpty && drafts != reviewedDrafts[ObjectIdentifier(controller)]
    }

    /// 終了の前の未保存の確認（終了の段階 `review-unsaved-changes`。T12、設計書 2.2）。終了してよければ true。
    ///
    /// すべてのウィンドウの保存を待って未保存の文書を数える。0 なら確かめない。1 つならそのウィンドウを前に出して文書 1 つの確認、
    /// 2 つ以上ならアプリのモーダルで「変更内容を確認…」の確認を出し、確認するならウィンドウを開いた順に前に出して確かめる。
    /// キャンセルと保存の失敗で終了をやめる。閉じる確認の最中なら、確認を重ねずに終了をやめる。
    /// この流れの中で「保存しない」を選び、その後に変わっていない文書は数えない（流れのやり直しで尋ね直さない）
    func reviewUnsavedChangesBeforeTermination() async -> Bool {
        guard !windowControllers.contains(where: \.isClosingWithReview) else { return false }
        for controller in windowControllers {
            await controller.session.documents.waitForPendingSaves()
        }
        let controllers = windowControllers
        for controller in controllers where hasUnreviewedDrafts(in: controller) {
            guard let window = controller.window else { return false }
            presentWindow(controller)
            let drafts = controller.session.reviewComments.drafts
            guard await unsavedChangesPrompter.confirmDiscardDrafts(count: drafts.count, on: window) else { return false }
            reviewedDrafts[ObjectIdentifier(controller)] = drafts
        }
        let unsaved = controllers.flatMap { $0.unreviewedUnsavedDocuments(excluding: terminationDiscards) }
        guard !unsaved.isEmpty else { return true }
        if unsaved.count >= 2 {
            // 尋ねる前の版を、「変更内容を破棄」を選んだ時点の版とする（アプリのモーダルの間は編集できない）
            let marks = unsaved.reduce(into: WorkspaceWindowController.DiscardedRevisions()) {
                $0.merge(WorkspaceWindowController.revisionMark(of: $1)) { $1 }
            }
            switch await unsavedChangesPrompter.askToReviewChanges(count: unsaved.count, reason: .quitting, on: nil) {
            case .cancel:
                return false
            case .discard:
                terminationDiscards.merge(marks) { $1 }
                return true
            case .review:
                break
            }
        }
        for controller in controllers where !controller.unreviewedUnsavedDocuments(excluding: terminationDiscards).isEmpty {
            presentWindow(controller)
            let review = await controller.reviewUnsavedChanges(summary: nil, discarded: terminationDiscards)
            terminationDiscards.merge(review.discarded) { $1 }
            guard review.approved else { return false }
        }
        return true
    }

    /// `identity` のフォルダを開いているウィンドウ。
    func windowController(for identity: WorkspaceFolder.Identity) -> WorkspaceWindowController? {
        windowControllers.first { $0.folderIdentity == identity }
    }

    /// 既定の前面への出し方。しまってあるウィンドウも元に戻す。
    static func showWindow(_ controller: WorkspaceWindowController) {
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// 最初のウィンドウは画面の中央に、2 つ目以降は前のウィンドウから少しずつずらして置く。
    /// 再起動の復元では、この後に AppKit が記録した位置と大きさを当てる。フォルダごとには保存しない（設計書 2.2）。
    private func position(_ window: NSWindow?) {
        guard let window else { return }
        if windowControllers.isEmpty {
            window.center()
            // 原点を渡すとウィンドウは動かず、次のウィンドウを置く位置だけが返る
            cascadePoint = window.cascadeTopLeft(from: .zero)
        } else {
            cascadePoint = window.cascadeTopLeft(from: cascadePoint)
        }
    }
}
