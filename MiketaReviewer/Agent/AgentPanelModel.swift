import AgentKit
import Foundation
import Observation
import WorkspaceKit
import os

/// 対話パネルに出す状態（設計書 2.3 の「エージェントの対話パネル」。AG-01、AG-14、AG-22、AG-29、WS-07）。
///
/// 信頼、CLI の検出、セッションの状態から、知らせ（理由と対処）と、送れるかを決める。純粋な値で、ビューに依存しない
struct AgentPanelState: Equatable {
    /// パネルの上端の知らせ。なければ nil
    var banner: Banner?
    /// Git リポジトリでないこと（ターンの変更を記録できない）を知らせるか
    var showsNotRepositoryNotice = false
    /// 送れるか（本文が空かどうかは入力欄が見る）
    var canSend = false
    /// 新しいセッションを始められるか
    var canStartSession = false
    /// 会話がないときの案内を出すか
    var showsEmptyState = false
    /// 進行中の表示（開始、再開、ターン）
    var isBusy = false
    /// ターンを止められるか（AG-03。T66）。送信の最中で、まだターンが始まっていない間は止められない
    var canStop = false

    enum Banner: Equatable {
        /// エージェントを使えないウィンドウ（ホストがエージェントを持たない）
        case unavailable
        /// 制限モード（WS-07）。対処は信頼済みへの切り替え
        case restricted
        /// CLI を探している
        case detecting
        /// CLI を使えない（理由ごとに対処を示す）
        case problem(AgentDetection.Problem)
        /// 検証済みより新しい版（警告して使う。AG-22）
        case newerThanVerified(installed: AgentVersion, verified: AgentVersion)
        /// 開始中・再開中
        case progress(String)
        /// 開始と送信の失敗
        case failure(String)

        /// 対処のボタン
        var action: Action? {
            switch self {
            case .restricted: .trustFolder
            case .problem: .checkAgain
            case .unavailable, .detecting, .newerThanVerified, .progress, .failure: nil
            }
        }
    }

    enum Action: Equatable {
        case trustFolder
        case checkAgain
    }

    /// CLI の検出の状態
    enum Detection: Equatable {
        case notStarted
        case detecting
        case detected(AgentDetection)
    }

    /// - Parameters:
    ///   - hasAgent: ホストがエージェントを持つか
    ///   - hasConversation: 会話の項目があるか
    ///   - isTurnActive: ターンが進んでいるか（送信の最中を含む）
    ///   - isTurnRunning: CLI がターンを進めているか（止められる）
    ///   - failure: 直前の開始・送信の失敗
    init(
        hasAgent: Bool,
        isTrusted: Bool,
        isRepository: Bool?,
        detection: Detection,
        session: AgentAreaSession?,
        isStarting: Bool,
        isTurnActive: Bool,
        isTurnRunning: Bool = false,
        hasConversation: Bool,
        failure: String? = nil
    ) {
        showsEmptyState = !hasConversation && session == nil
        guard hasAgent else {
            banner = .unavailable
            return
        }
        guard isTrusted else {
            banner = .restricted
            return
        }
        showsNotRepositoryNotice = isRepository == false
        let isResuming = session?.status == .resuming
        isBusy = isStarting || isResuming || isTurnActive
        // 動いているターンは、検出（次の開始と再開のためのもの）が探し直しの最中や失敗でも止められる
        canStop = isTurnRunning
        switch detection {
        case .notStarted, .detecting:
            banner = .detecting
            return
        case .detected(let detected):
            if let problem = detected.problem {
                banner = .problem(problem)
                return
            }
            if case .newerThanVerified(let verified) = detected.compatibility, let version = detected.version {
                banner = .newerThanVerified(installed: version, verified: verified)
            }
        }
        if isStarting {
            banner = .progress(AgentStrings.starting)
        } else if isResuming {
            banner = .progress(AgentStrings.resuming)
        } else if let failure {
            banner = .failure(failure)
        }
        canStartSession = !isStarting && !isResuming
        canSend = !isBusy
    }
}

/// 知らせの文字列
enum AgentPanelBannerPresentation {
    struct Content: Equatable {
        var title: String?
        var message: String
        var actionTitle: String?
        /// 警告の体裁（黄色の記号）にするか
        var isWarning: Bool
        var showsProgress: Bool
    }

    static func content(_ banner: AgentPanelState.Banner) -> Content {
        let action = banner.action.map(actionTitle)
        switch banner {
        case .unavailable:
            return Content(title: AgentStrings.unavailableTitle, message: AgentStrings.unavailableMessage, isWarning: true, showsProgress: false)
        case .restricted:
            return Content(title: AgentStrings.restrictedTitle, message: AgentStrings.restrictedMessage, actionTitle: action, isWarning: false, showsProgress: false)
        case .detecting:
            return Content(title: nil, message: AgentStrings.detecting, isWarning: false, showsProgress: true)
        case .problem(let problem):
            let (title, message) = text(problem)
            return Content(title: title, message: message, actionTitle: action, isWarning: true, showsProgress: false)
        case .newerThanVerified(let installed, let verified):
            return Content(
                title: nil, message: AgentStrings.newerThanVerified(installed: installed.description, verified: verified.description),
                isWarning: true, showsProgress: false
            )
        case .progress(let message):
            return Content(title: nil, message: message, isWarning: false, showsProgress: true)
        case .failure(let message):
            return Content(title: nil, message: message, isWarning: true, showsProgress: false)
        }
    }

    static func actionTitle(_ action: AgentPanelState.Action) -> String {
        switch action {
        case .trustFolder: AgentStrings.trustFolder
        case .checkAgain: AgentStrings.checkAgain
        }
    }

    static func text(_ problem: AgentDetection.Problem) -> (String, String) {
        switch problem {
        case .invalidOverride(let failure):
            let path: String = switch failure {
            case .overrideNotFound(let url), .overrideNotRunnable(let url): url.path(percentEncoded: false)
            case .failed: ""
            }
            return (AgentStrings.invalidOverrideTitle, AgentStrings.invalidOverrideMessage(path: path))
        case .notFound:
            return (AgentStrings.notFoundTitle, AgentStrings.notFoundMessage)
        case .versionUnknown:
            return (AgentStrings.versionUnknownTitle, AgentStrings.versionUnknownMessage)
        case .tooOld(let installed, let minimum):
            return (AgentStrings.tooOldTitle, AgentStrings.tooOldMessage(installed: installed.description, minimum: minimum.description))
        case .notLoggedIn:
            return (AgentStrings.notLoggedInTitle, AgentStrings.notLoggedInMessage)
        }
    }
}

/// 2 つのスナップショットの間で変わったファイル（T70。`TurnChangeReading.turnChanges(from:to:)`）
typealias SessionChangesSource = @MainActor (
    _ start: TurnSummaryRecord.SnapshotReference, _ end: TurnSummaryRecord.SnapshotReference
) async throws -> [TurnSummaryRecord.ChangedFile]

/// 編集の提案の出どころ（T68。AG-07）。要求のパスをワークスペースのパスにし、行の要約の差分を計算する
struct EditProposalSource {
    let resolver: FileLocationResolver
    /// 提案の差分（`OpenDocuments.editProposalContent(_:)`）
    let content: @MainActor (EditProposal) async throws -> DiffTabContent
}

/// 対話パネルのモデル（設計書 2.3、2.5）。`AgentArea` の操作と、CLI の検出、直前の失敗を持つ
@MainActor
@Observable
final class AgentPanelModel {
    /// ウィンドウのエージェントの領域。ホストがエージェントを持たなければ nil
    let area: AgentArea?
    /// 使うプロバイダ（P0 は Claude Code だけ）
    let providerID: AgentProviderID
    private(set) var detection: AgentPanelState.Detection = .notStarted
    /// 直前の開始・送信の失敗
    private(set) var failure: String?
    /// 送信の最中（送信が戻るまで）
    private(set) var isSending = false

    /// 編集の提案の要約（T68）。計算を終えた要求だけ
    private(set) var proposalSummaries: [PermissionRequestID: EditProposalSummary] = [:]

    @ObservationIgnored private let hosting: (any AgentHosting)?
    @ObservationIgnored private let editProposals: EditProposalSource?
    /// 2 つのスナップショットの間で変わったファイル（T70。`TurnChangeReading.turnChanges(from:to:)`）
    @ObservationIgnored private let sessionChanges: SessionChangesSource?
    @ObservationIgnored private var proposalSummaryTasks: [PermissionRequestID: Task<Void, Never>] = [:]
    @ObservationIgnored private let isTrusted: @MainActor () -> Bool
    @ObservationIgnored private let isRepository: @MainActor () -> Bool?
    @ObservationIgnored private var detectionTask: Task<Void, Never>?
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "App.agent")

    init(
        area: AgentArea?,
        hosting: (any AgentHosting)?,
        providerID: AgentProviderID = .claudeCode,
        isTrusted: @escaping @MainActor () -> Bool,
        isRepository: @escaping @MainActor () -> Bool?,
        editProposals: EditProposalSource? = nil,
        sessionChanges: SessionChangesSource? = nil
    ) {
        self.area = area
        self.hosting = hosting
        self.editProposals = editProposals
        self.sessionChanges = sessionChanges
        self.providerID = providerID
        self.isTrusted = isTrusted
        self.isRepository = isRepository
    }

    isolated deinit {
        detectionTask?.cancel()
        proposalSummaryTasks.values.forEach { $0.cancel() }
    }

    /// 今の状態。信頼とリポジトリの状態も読むので、購読するとそれらの変化でも届く
    var state: AgentPanelState {
        AgentPanelState(
            hasAgent: area != nil && hosting?.agentProvider(providerID) != nil,
            isTrusted: isTrusted(),
            isRepository: isRepository(),
            detection: detection,
            session: area?.session,
            isStarting: area?.isStarting ?? false,
            isTurnActive: isSending || area?.coordinator?.currentTurn != nil,
            isTurnRunning: area?.coordinator?.currentTurn != nil,
            hasConversation: !(area?.conversation.items.isEmpty ?? true),
            failure: failure
        )
    }

    /// CLI を探す（信頼済みのときだけ。結果はキャッシュせず、呼ぶたびに探し直す。設計書 6.8）
    func detect() {
        guard isTrusted(), let provider = hosting?.agentProvider(providerID) else { return }
        detectionTask?.cancel()
        detection = .detecting
        detectionTask = Task { [weak self] in
            let result = await provider.detect()
            guard let self, !Task.isCancelled else { return }
            self.detection = .detected(result)
        }
    }

    /// 検出を待つ（テスト用）
    func waitForDetection() async {
        await detectionTask?.value
    }

    /// 検出がまだなら始める（パネルが出たとき、信頼済みになったとき）
    func detectIfNeeded() {
        guard detection == .notStarted else { return }
        detect()
    }

    /// 新しいセッションを始める
    func startNewSession() async {
        guard let area, state.canStartSession else { return }
        failure = nil
        do {
            try await area.startNewSession(provider: providerID)
        } catch {
            report(error, fallback: AgentStrings.startFailed)
        }
    }

    // MARK: - セッションの一覧と再開（AG-10。T69）

    /// 再開できるセッションの一覧（索引と外部の一覧）。エージェントがなければ空
    func listSessions() async -> [AgentSessionListItem] {
        guard let area else { return [] }
        return await area.listSessions(provider: providerID)
    }

    /// 一覧の項目のセッションを開く（CLI は次に送るときに再開する）。開けたら true
    @discardableResult
    func openSession(_ item: AgentSessionListItem) async -> Bool {
        guard let area, state.canStartSession else { return false }
        failure = nil
        do {
            try await area.openSession(item)
            return true
        } catch {
            report(error, fallback: AgentStrings.openSessionFailed)
            return false
        }
    }

    /// 送る。セッションがなければ、先に新しいセッションを始める。送れたら true
    @discardableResult
    func send(_ text: String) async -> Bool {
        await send([.text(text)])
    }

    /// 送る（参照を含む。T66）。セッションがなければ、先に新しいセッションを始める。送れたら true
    ///
    /// - Parameter inNewSession: 今のセッションがあっても、新しいセッションを始めてから送る（レビューコメントの送信先。T72、M14）
    @discardableResult
    func send(_ contents: [PromptContent], inNewSession: Bool = false) async -> Bool {
        let isEmpty = contents.allSatisfy { content in
            if case .text(let text) = content { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
        guard let area, !isEmpty, state.canSend, !inNewSession || state.canStartSession else { return false }
        failure = nil
        isSending = true
        defer { isSending = false }
        if inNewSession || area.session == nil {
            do {
                try await area.startNewSession(provider: providerID)
            } catch {
                report(error, fallback: AgentStrings.startFailed)
                return false
            }
        }
        do {
            try await area.send(contents)
            return true
        } catch {
            report(error, fallback: AgentStrings.sendFailed)
            return false
        }
    }

    /// ターンを止める（AG-03。T66）。止められないときは何もしない
    func stop() async {
        guard let area, state.canStop else { return }
        do {
            try await area.interrupt()
        } catch {
            Self.logger.error("Interrupting the turn failed: \(String(describing: error), privacy: .private)")
            failure = AgentStrings.stopFailed
        }
    }

    // MARK: - 権限要求（AG-06。T67）

    /// 応答を待っている最初の権限要求（メニューの項目が応える）
    var pendingPermissionRequest: PermissionRequest? {
        for item in area?.conversation.items ?? [] {
            if case .permissionRequest(let request, .pending) = item.content { return request }
        }
        return nil
    }

    /// 応答を待っている権限要求の ID（T68。提案のタブを閉じる）
    var pendingPermissionRequestIDs: Set<PermissionRequestID> {
        var ids = Set<PermissionRequestID>()
        for item in area?.conversation.items ?? [] {
            if case .permissionRequest(let request, .pending) = item.content { ids.insert(request.id) }
        }
        return ids
    }

    /// 応答を待っている権限要求。なければ（応えた、取り下げられた）nil
    func pendingPermissionRequest(withID id: PermissionRequestID) -> PermissionRequest? {
        for item in area?.conversation.items ?? [] {
            if case .permissionRequest(let request, .pending) = item.content, request.id == id { return request }
        }
        return nil
    }

    /// 権限要求に応える。応えられなければ知らせに出す
    func respond(to request: PermissionRequestID, with decision: PermissionDecision) async {
        guard let area else { return }
        do {
            try await area.respond(to: request, with: decision)
        } catch {
            Self.logger.error("Answering the permission request failed: \(String(describing: error), privacy: .private)")
            failure = AgentStrings.respondFailed
        }
    }

    // MARK: - 編集の提案（AG-07。T68）

    /// 権限要求の編集の提案。提案がないか、ワークスペースの外を指すなら nil
    func proposal(for request: PermissionRequest) -> EditProposal? {
        editProposals.flatMap { EditProposal(request, resolver: $0.resolver) }
    }

    /// 応答を待っている提案のうち、まだ計算していないものの要約を計算する（会話が変わるたびに呼ぶ）。
    /// 計算できなければ（読めない、バイナリ）要約を出さない
    func loadProposalSummaries() {
        guard let editProposals else { return }
        for item in area?.conversation.items ?? [] {
            guard case .permissionRequest(let request, .pending) = item.content,
                  proposalSummaryTasks[request.id] == nil, let proposal = proposal(for: request) else { continue }
            let id = request.id
            proposalSummaryTasks[id] = Task { [weak self] in
                let content = try? await editProposals.content(proposal)
                guard let self, !Task.isCancelled, let summary = content.flatMap(EditProposalSummary.init) else { return }
                self.proposalSummaries[id] = summary
            }
        }
    }

    /// 要約の計算を待つ（テスト用）
    func waitForProposalSummaries() async {
        for task in proposalSummaryTasks.values {
            await task.value
        }
    }

    // MARK: - モードとモデル（AG-08、AG-09。T67）

    /// 権限モード、モデル、推論の強さの選択の状態
    var controls: AgentControlsState {
        AgentControlsState(capabilities: area?.capabilities, isTurnActive: state.isBusy)
    }

    /// 権限モードを切り替える。権限確認を省略するモードの警告は、ビューが先に出す
    func setMode(_ id: String) async {
        guard let area, controls.mode.isEnabled else { return }
        do {
            try await area.setMode(AgentModeID(rawValue: id))
        } catch {
            Self.logger.error("Switching the permission mode failed: \(String(describing: error), privacy: .private)")
            failure = AgentStrings.modeChangeFailed
        }
    }

    /// モデルと推論の強さを切り替える。推論の強さは、新しいモデルの候補にあるときだけ渡す
    func setModel(_ id: String, effort: String?) async {
        guard let area, let capabilities = area.capabilities, controls.model.isEnabled || controls.effort.isEnabled else { return }
        let model = AgentModelID(rawValue: id)
        let efforts = capabilities.models.first { $0.id == model }?.efforts ?? []
        let effort = effort.map(ReasoningEffort.init(rawValue:)).flatMap { efforts.contains($0) ? $0 : nil }
        do {
            try await area.setModel(model, effort: effort)
        } catch {
            Self.logger.error("Switching the model failed: \(String(describing: error), privacy: .private)")
            failure = AgentStrings.modelChangeFailed
        }
    }

    // MARK: - ターンの差分（T70。AG-13、DF-19）

    /// 会話のターンの要約
    var turnSummaries: [TurnSummaryRecord] {
        area?.conversation.items.compactMap { item in
            if case .turnSummary(let summary) = item.content { summary } else { nil }
        } ?? []
    }

    /// ターンの要約のファイルの「このターンでの変更」。要約がない、記録がない、番号が範囲の外なら nil
    func turnChangeTarget(turn: TurnID, fileIndex: Int) -> TurnChangeTarget? {
        guard let summary = turnSummaries.last(where: { $0.turn == turn }),
              case .compared(let files) = summary.comparison, files.indices.contains(fileIndex)
        else { return nil }
        return TurnChangeTarget.turn(summary, file: files[fileIndex])
    }

    /// 「このセッション全体の変更」の最初のファイル。両端がなければ nil。変更がない、比べられないときは知らせを出して nil
    func sessionChangeTarget() async -> TurnChangeTarget? {
        guard let sessionChanges, let bounds = TurnChangeTarget.sessionBounds(of: turnSummaries) else { return nil }
        do {
            let files = try await sessionChanges(bounds.start, bounds.end)
            guard let first = files.first else {
                failure = AgentStrings.noSessionChanges
                return nil
            }
            failure = nil
            return TurnChangeTarget(scope: .session, start: bounds.start, end: bounds.end, files: files, file: first)
        } catch {
            Self.logger.error("Comparing the session failed: \(String(describing: error), privacy: .private)")
            failure = AgentStrings.sessionChangesFailed
            return nil
        }
    }

    private func report(_ error: AgentAreaError, fallback: String) {
        Self.logger.error("Agent operation failed: \(String(describing: error), privacy: .private)")
        switch error {
        case .send(.saveFailed):
            failure = AgentStrings.saveFailed
        case .send(.cancelled):
            failure = nil
        case .startFailed, .send, .untrusted, .providerUnavailable, .noSession, .busy:
            failure = fallback
        }
    }
}
