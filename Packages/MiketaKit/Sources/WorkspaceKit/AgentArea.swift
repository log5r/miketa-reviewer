import AgentKit
import Foundation
import os

/// ホストからエージェントのプロバイダを得る口（設計 2.5）。ローカルのホストが実装する
public protocol AgentHosting: Sendable {
    /// セッションの作業ディレクトリ（ワークスペースのフォルダ。仕様 4.6）
    var agentWorkingDirectory: URL { get }
    /// プロバイダ。使えないものは nil
    func agentProvider(_ id: AgentProviderID) -> (any AgentProvider)?
}

/// `AgentArea` が使うもの（設計 2.5）
public struct AgentAreaEnvironment {
    public var hosting: any AgentHosting
    /// ワークスペースが信頼済みか（WS-07）。偽ならセッションを作らない
    public var isTrusted: @MainActor () -> Bool
    /// 索引と会話の記録
    public var store: AgentSessionStore
    /// セッションごとにターンの境界の環境を作る。通知の受け手は `AgentArea` が自分に差し替え、
    /// 要約を記録してから元の受け手に渡す
    public var turnEnvironment: @MainActor () -> TurnEnvironment
    /// 開始と再開の最初の権限モード（設定。T75、AG-08、SET-06）。nil ならプロバイダの既定。開始と再開のたびに読む
    public var defaultMode: @MainActor () -> AgentModeID?
    public var now: @Sendable () -> Date

    public init(
        hosting: any AgentHosting,
        isTrusted: @escaping @MainActor () -> Bool,
        store: AgentSessionStore,
        turnEnvironment: @escaping @MainActor () -> TurnEnvironment,
        defaultMode: @escaping @MainActor () -> AgentModeID? = { nil },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.hosting = hosting
        self.isTrusted = isTrusted
        self.store = store
        self.turnEnvironment = turnEnvironment
        self.defaultMode = defaultMode
        self.now = now
    }
}

/// エージェントの領域の今のセッション
public struct AgentAreaSession: Sendable, Hashable {
    public var reference: AgentSessionReference
    public var status: Status

    public enum Status: Sendable, Hashable {
        /// 保存した ID。CLI は動いていない。次に送るときに再開する
        case suspended
        /// 再開の最中
        case resuming
        /// CLI が動いている
        case running
        /// CLI が終わった。次に送るときに同じ ID で再開する
        case ended(AgentTermination)
    }

    public init(reference: AgentSessionReference, status: Status) {
        self.reference = reference
        self.status = status
    }
}

/// エージェントの領域の操作の失敗
public enum AgentAreaError: Error {
    /// 信頼されていないワークスペース（WS-07）。セッションを作らない
    case untrusted
    case providerUnavailable(AgentProviderID)
    /// セッションがない
    case noSession
    /// 開始・再開の最中
    case busy
    /// 開始・再開の失敗（プロバイダのエラー）
    case startFailed(any Error)
    /// 送信の失敗（設計 6.4）
    case send(TurnSendError)
}

/// ウィンドウのエージェントのセッションと、その会話（設計 2.5。WS-05、WS-07、AG-10）
@MainActor
@Observable
public final class AgentArea {
    /// 今のセッション。なければ nil
    public private(set) var session: AgentAreaSession?
    /// 新しいセッションを始めている最中
    public private(set) var isStarting = false
    /// 会話の項目
    public private(set) var conversation = ConversationBuilder()
    /// 最後の会話の変化。表示は変わった項目だけを作り直す
    public private(set) var lastConversationChange: ConversationChange = .none
    /// 動いているセッションのターンの境界
    public private(set) var coordinator: TurnCoordinator?
    /// 動いているセッションの能力（権限モードとモデルの候補、今の値。AG-08、AG-09、AG-28）。動いている
    /// セッションがなければ nil
    public private(set) var capabilities: AgentCapabilities?

    /// ウィンドウの状態に保存するもの（設計 7.2）
    public var state: AgentAreaState {
        AgentAreaState(session: session?.reference)
    }

    @ObservationIgnored private let environment: AgentAreaEnvironment
    @ObservationIgnored private var agentSession: (any AgentSession)?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var recorder: TranscriptRecorder?
    /// 送信の最中の本文。`turnStarted` で記録に使う
    @ObservationIgnored private var pendingPrompt: [PromptContent]?
    /// 送信（再開を含む）の最中。重ねた送信は、共有の状態に触れる前に断る
    @ObservationIgnored private var isSending = false
    /// 動いているセッションの開始・再開。閉じるときに終わりを待つ
    @ObservationIgnored private var startup: Task<Result<any AgentSession, any Error>, Never>?
    /// `close()` のたびに進める。開始・再開の間に閉じられたかを知る
    @ObservationIgnored private var closeGeneration = 0
    /// 送信が戻った後、まだ `turnStarted` が届いていないターンの本文
    @ObservationIgnored private var promptsAwaitingStart: [TurnID: [PromptContent]] = [:]
    @ObservationIgnored private var startedTurns: Set<TurnID> = []
    /// 元の通知の受け手（アプリ）
    @ObservationIgnored private var forwardNotifier: (any TurnNotifying)?

    static let logger = TranscriptFile.logger

    public init(environment: AgentAreaEnvironment) {
        self.environment = environment
    }

    // MARK: - 復元と開始

    /// 保存した状態から戻す。記録を読んで会話を出し、セッションを `suspended` にする。CLI は起動しない
    public func restore(_ state: AgentAreaState) async {
        guard session == nil, !isStarting, let reference = state.session else { return }
        session = AgentAreaSession(reference: reference, status: .suspended)
        let loaded = await environment.store.loadTranscript(reference)
        guard session?.reference == reference else { return }
        conversation = ConversationBuilder(loaded.records.map(\.entry))
        // CLI は動いていないので、記録に応答待ちのまま残った要求（アプリが異常終了した）には応えられない
        conversation.resolvePendingPermissions()
        lastConversationChange = .none
        recorder = environment.store.recorder(for: reference)
    }

    /// 新しいセッションを始める。今のセッションは閉じる
    public func startNewSession(provider id: AgentProviderID) async throws(AgentAreaError) {
        guard environment.isTrusted() else { throw .untrusted }
        guard !isStarting, session?.status != .resuming else { throw .busy }
        guard let provider = environment.hosting.agentProvider(id) else { throw .providerUnavailable(id) }
        isStarting = true
        defer { isStarting = false }
        await closeSession()
        let config = AgentSessionConfig(workingDirectory: environment.hosting.agentWorkingDirectory, mode: environment.defaultMode())
        let started = try await runStartup { try await provider.startSession(config) }
        let reference = AgentSessionReference(provider: id, id: started.id)
        session = AgentAreaSession(reference: reference, status: .running)
        conversation = ConversationBuilder()
        lastConversationChange = .none
        recorder = environment.store.recorder(for: reference)
        let now = environment.now()
        environment.store.updateIndex { index in
            guard index.record(for: reference) == nil else { return }
            index.sessions.append(AgentSessionRecord(provider: reference.provider, id: reference.id, createdAt: now, updatedAt: now))
        }
        attach(started)
    }

    // MARK: - 一覧と開く（T69。AG-10、WS-05）

    /// プロバイダ `id` のセッションの一覧。索引と、プロバイダの外部の一覧（最善努力。失敗したら空とみなす）を併せる。
    /// 今のセッションも含む。CLI は起動しない
    public func listSessions(provider id: AgentProviderID) async -> [AgentSessionListItem] {
        let index = await environment.store.loadIndex().sessions.filter { $0.provider == id }
        var external: [AgentSessionSummary] = []
        if let provider = environment.hosting.agentProvider(id) {
            do {
                external = try await provider.listSessions(cwd: environment.hosting.agentWorkingDirectory)
                    .filter { $0.provider == id }
            } catch {
                Self.logger.error("Listing the external sessions failed: \(String(describing: error), privacy: .private)")
            }
        }
        return AgentSessionList.merge(index: index, external: external)
    }

    /// 一覧の項目のセッションを開く。今のセッションを閉じ（記録は残る）、選んだセッションを `suspended` にして、
    /// 記録を読んで会話を出す。CLI は次に送るときに再開する。外部のセッションは索引に足す（会話は空。M11）
    public func openSession(_ item: AgentSessionListItem) async throws(AgentAreaError) {
        guard environment.isTrusted() else { throw .untrusted }
        guard !isStarting, !isSending, session?.status != .resuming else { throw .busy }
        let reference = item.reference
        guard session?.reference != reference else { return }
        isStarting = true
        defer { isStarting = false }
        let generation = closeGeneration
        await closeSession()
        // 閉じる間にウィンドウが閉じられたら（`close()`）、開かない
        guard generation == closeGeneration else { return }
        session = AgentAreaSession(reference: reference, status: .suspended)
        conversation = ConversationBuilder()
        lastConversationChange = .none
        recorder = nil
        if item.origin == .external {
            let date = item.updatedAt ?? environment.now()
            let title = item.title
            environment.store.updateIndex { index in
                guard index.record(for: reference) == nil else { return }
                index.sessions.append(AgentSessionRecord(
                    provider: reference.provider, id: reference.id, title: title, createdAt: date, updatedAt: date
                ))
            }
        }
        let loaded = await environment.store.loadTranscript(reference)
        guard session?.reference == reference, generation == closeGeneration else { return }
        conversation = ConversationBuilder(loaded.records.map(\.entry))
        // CLI は動いていないので、応答待ちのまま残った要求には応えられない（`restore` と同じ）
        conversation.resolvePendingPermissions()
        lastConversationChange = .none
        recorder = environment.store.recorder(for: reference)
    }

    /// 保存したセッションか終わったセッションを、同じ ID で再開する
    private func resume() async throws(AgentAreaError) {
        guard let current = session else { throw .noSession }
        guard environment.isTrusted() else { throw .untrusted }
        guard let provider = environment.hosting.agentProvider(current.reference.provider) else {
            throw .providerUnavailable(current.reference.provider)
        }
        session?.status = .resuming
        let resumed: any AgentSession
        let id = current.reference.id
        let config = AgentSessionConfig(workingDirectory: environment.hosting.agentWorkingDirectory, mode: environment.defaultMode())
        do {
            resumed = try await runStartup { try await provider.resumeSession(id, config: config) }
        } catch {
            session?.status = current.status
            throw error
        }
        var reference = current.reference
        if resumed.id != reference.id {
            // プロバイダが別の ID を返したら、それを今のセッションにする（会話は続きとして出す）
            Self.logger.notice("The resumed session has a different ID")
            reference.id = resumed.id
            let now = environment.now()
            let added = reference
            environment.store.updateIndex { index in
                guard index.record(for: added) == nil else { return }
                index.sessions.append(AgentSessionRecord(provider: added.provider, id: added.id, createdAt: now, updatedAt: now))
            }
            recorder = environment.store.recorder(for: reference)
        } else if recorder == nil {
            recorder = environment.store.recorder(for: reference)
        }
        session = AgentAreaSession(reference: reference, status: .running)
        attach(resumed)
    }

    /// セッションの開始・再開を、閉じるときに待てる形で行う。待つ間に閉じられたら、できたセッションは
    /// `close()` が閉じ、ここは `startFailed(CancellationError())` を投げる（付けない）
    private func runStartup(_ operation: @escaping @Sendable () async throws -> any AgentSession) async throws(AgentAreaError) -> any AgentSession {
        let generation = closeGeneration
        let task = Task { () -> Result<any AgentSession, any Error> in
            do {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        startup = task
        let result = await task.value
        if startup == task {
            startup = nil
        }
        switch result {
        case .success(let started):
            guard generation == closeGeneration else { throw .startFailed(CancellationError()) }
            return started
        case .failure(let error):
            throw .startFailed(error)
        }
    }

    /// セッションの出来事を読み始め、ターンの境界を作る
    private func attach(_ agentSession: any AgentSession) {
        self.agentSession = agentSession
        var turnEnvironment = environment.turnEnvironment()
        forwardNotifier = turnEnvironment.notifier
        turnEnvironment.notifier = self
        coordinator = TurnCoordinator(session: agentSession, environment: turnEnvironment)
        capabilities = nil
        let events = agentSession.events
        eventTask = Task { [weak self] in
            let initial = await agentSession.capabilities
            if let self, self.agentSession === agentSession, self.capabilities == nil {
                self.capabilities = initial
            }
            for await event in events {
                guard let self else { return }
                await self.receive(event, from: agentSession)
            }
        }
    }

    // MARK: - 送信と応答

    /// 送る。保存したセッションか終わったセッションなら、先に同じ ID で再開する
    @discardableResult
    public func send(_ content: [PromptContent], withoutSnapshot: Bool = false) async throws(AgentAreaError) -> TurnID {
        guard let current = session else { throw .noSession }
        // 送信の最中（保存や開始時の記録を待っている間）の送信は、送っている本文を上書きする前に断る
        guard !isSending else { throw .send(.turnInProgress) }
        isSending = true
        defer { isSending = false }
        switch current.status {
        case .resuming:
            throw .busy
        case .suspended, .ended:
            try await resume()
        case .running:
            break
        }
        guard let coordinator, let reference = session?.reference else { throw .noSession }
        pendingPrompt = content
        defer { pendingPrompt = nil }
        let turn: TurnID
        do {
            turn = try await coordinator.send(content, withoutSnapshot: withoutSnapshot)
        } catch {
            throw .send(error)
        }
        if !startedTurns.contains(turn) {
            promptsAwaitingStart[turn] = content
        }
        let title = AgentSessionRecord.title(from: content)
        let now = environment.now()
        environment.store.updateIndex { index in
            index.modify(reference) { record in
                if record.title == nil { record.title = title }
                record.updatedAt = now
            }
        }
        return turn
    }

    /// 権限要求に応え、応答を記録する
    public func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws {
        guard let agentSession else { throw AgentAreaError.noSession }
        try await agentSession.respond(to: request, with: decision)
        record(.permissionDecision(request, decision), raw: nil)
    }

    /// ターンを止める（AG-03）
    public func interrupt() async throws {
        guard let agentSession else { throw AgentAreaError.noSession }
        try await agentSession.interrupt()
    }

    /// 権限モードを切り替える（AG-08）。権限確認を省略するモードの警告は呼ぶ側が出す。成功したら能力を読み直す
    public func setMode(_ mode: AgentModeID) async throws {
        guard let agentSession else { throw AgentAreaError.noSession }
        try await agentSession.setMode(mode)
        await refreshCapabilities(of: agentSession)
    }

    /// モデルと推論の強さを切り替える（AG-09）。成功したら能力を読み直す
    public func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws {
        guard let agentSession else { throw AgentAreaError.noSession }
        try await agentSession.setModel(model, effort: effort)
        await refreshCapabilities(of: agentSession)
    }

    private func refreshCapabilities(of source: any AgentSession) async {
        let updated = await source.capabilities
        guard source === agentSession else { return }
        capabilities = updated
    }

    /// CLI を終え、出来事を読み終えて、記録を書き終えるまで待つ。開始・再開の最中なら、それが終わるのを待ち、
    /// できたセッションを付けずに閉じる
    public func close() async {
        closeGeneration += 1
        if let startup, case .success(let started) = await startup.value {
            await started.close()
        }
        await closeSession()
        await environment.store.flush()
    }

    private func closeSession() async {
        guard let agentSession else { return }
        await agentSession.close()
        // terminated まで読む（列は terminated の後に終わる）
        await eventTask?.value
        detach()
    }

    private func detach() {
        agentSession = nil
        eventTask = nil
        coordinator = nil
        capabilities = nil
        forwardNotifier = nil
        promptsAwaitingStart.removeAll()
        startedTurns.removeAll()
    }

    // MARK: - 出来事

    private func receive(_ event: AgentEvent, from source: any AgentSession) async {
        guard source === agentSession else { return }
        let entry: TranscriptEntry?
        if case .turnStarted(let turn) = event.kind {
            startedTurns.insert(turn)
            entry = .turnStarted(turn, prompt: promptsAwaitingStart.removeValue(forKey: turn) ?? pendingPrompt ?? [])
        } else if let converted = TranscriptEntry(event.kind), converted != .other || event.raw != nil {
            entry = converted
        } else {
            entry = nil
        }
        if case .terminated(let termination) = event.kind {
            // ターンの途中で終わったら、要約を終了より先に記録する
            await coordinator?.handle(event)
            if let entry { record(entry, raw: event.raw) }
            guard source === agentSession else { return }
            session?.status = .ended(termination)
            agentSession = nil
            coordinator = nil
            capabilities = nil
            forwardNotifier = nil
            return
        }
        if case .capabilitiesChanged(let changed) = event.kind {
            capabilities = changed
        }
        if let entry {
            record(entry, raw: event.raw)
        }
        await coordinator?.handle(event)
    }

    /// 記録し、会話に当てる
    private func record(_ entry: TranscriptEntry, raw: RawMessage?) {
        recorder?.append(TranscriptRecord(date: environment.now(), entry: entry, raw: raw))
        lastConversationChange = conversation.apply(entry)
    }
}

// MARK: - 通知の中継

extension AgentArea: TurnNotifying {
    /// 要約を記録し、索引の更新日時を進めてから、元の受け手に渡す
    public func turnDidEnd(_ summary: TurnSummary) {
        record(.turnSummary(TurnSummaryRecord(summary)), raw: nil)
        if let reference = session?.reference {
            let now = environment.now()
            environment.store.updateIndex { index in
                index.modify(reference) { $0.updatedAt = now }
            }
        }
        forwardNotifier?.turnDidEnd(summary)
    }

    public func permissionRequested(_ request: PermissionRequest) {
        forwardNotifier?.permissionRequested(request)
    }
}
