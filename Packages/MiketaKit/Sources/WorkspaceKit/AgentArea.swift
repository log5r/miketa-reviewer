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
    public var now: @Sendable () -> Date

    public init(
        hosting: any AgentHosting,
        isTrusted: @escaping @MainActor () -> Bool,
        store: AgentSessionStore,
        turnEnvironment: @escaping @MainActor () -> TurnEnvironment,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.hosting = hosting
        self.isTrusted = isTrusted
        self.store = store
        self.turnEnvironment = turnEnvironment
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
        let started: any AgentSession
        do {
            started = try await provider.startSession(AgentSessionConfig(workingDirectory: environment.hosting.agentWorkingDirectory))
        } catch {
            throw .startFailed(error)
        }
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

    /// 保存したセッションか終わったセッションを、同じ ID で再開する
    private func resume() async throws(AgentAreaError) {
        guard let current = session else { throw .noSession }
        guard environment.isTrusted() else { throw .untrusted }
        guard let provider = environment.hosting.agentProvider(current.reference.provider) else {
            throw .providerUnavailable(current.reference.provider)
        }
        session?.status = .resuming
        let resumed: any AgentSession
        do {
            resumed = try await provider.resumeSession(
                current.reference.id,
                config: AgentSessionConfig(workingDirectory: environment.hosting.agentWorkingDirectory)
            )
        } catch {
            session?.status = current.status
            throw .startFailed(error)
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

    /// セッションの出来事を読み始め、ターンの境界を作る
    private func attach(_ agentSession: any AgentSession) {
        self.agentSession = agentSession
        var turnEnvironment = environment.turnEnvironment()
        forwardNotifier = turnEnvironment.notifier
        turnEnvironment.notifier = self
        coordinator = TurnCoordinator(session: agentSession, environment: turnEnvironment)
        let events = agentSession.events
        eventTask = Task { [weak self] in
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

    /// CLI を終え、出来事を読み終えて、記録を書き終えるまで待つ
    public func close() async {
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
            forwardNotifier = nil
            return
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
