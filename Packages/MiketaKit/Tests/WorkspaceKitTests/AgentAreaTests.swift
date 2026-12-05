import AgentKit
import Foundation
import GitKit
import Synchronization
import Testing
@testable import WorkspaceKit

/// エージェントの領域（設計 2.5。T63。WS-05、WS-07、AG-10、NFR-11）
@MainActor
final class AgentAreaTests {
    // MARK: 偽物

    /// 出来事を手で流せるセッション
    final class FakeSession: AgentSession {
        let id: AgentSessionID
        let events: AsyncStream<AgentEvent>
        private let continuation: AsyncStream<AgentEvent>.Continuation
        private let state = Mutex<(turns: Int, prompts: [[PromptContent]], responses: [PermissionDecision], closed: Bool)>(
            (0, [], [], false)
        )

        /// `turnStarted` を流した後、`prompt` が戻る前に呼ぶ
        let afterTurnStarted = Mutex<(@Sendable () async -> Void)?>(nil)

        init(id: AgentSessionID) {
            self.id = id
            (events, continuation) = AsyncStream.makeStream()
        }

        var prompts: [[PromptContent]] { state.withLock { $0.prompts } }
        var responses: [PermissionDecision] { state.withLock { $0.responses } }
        var isClosed: Bool { state.withLock { $0.closed } }

        func emit(_ kind: AgentEvent.Kind, raw: String? = nil) {
            continuation.yield(AgentEvent(kind, raw: raw.map { RawMessage(Data($0.utf8)) }))
        }

        /// 能力。モードとモデルの切り替えはここを変える
        let currentCapabilities = Mutex(AgentCapabilities(
            modes: [AgentMode(id: "default"), AgentMode(id: "plan")], currentMode: "default", canSwitchMode: true,
            models: [AgentModel(id: "sonnet"), AgentModel(id: "opus", efforts: ["low", "high"])], currentModel: "sonnet", canSwitchModel: true
        ))
        var capabilities: AgentCapabilities { get async { currentCapabilities.withLock { $0 } } }

        func prompt(_ content: [PromptContent]) async throws -> TurnID {
            let turn = state.withLock { state in
                state.turns += 1
                state.prompts.append(content)
                return TurnID("turn-\(state.turns)")
            }
            emit(.turnStarted(turn))
            if let afterTurnStarted = afterTurnStarted.withLock({ $0 }) { await afterTurnStarted() }
            return turn
        }

        /// Claude Code のセッションと同じく、応答を送る前に取り消し（`permissionRequestResolved`）を出し、
        /// 出来事の列が先に進む間を置く
        func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws {
            state.withLock { $0.responses.append(decision) }
            emit(.permissionRequestResolved(request))
            for _ in 0..<20 { await Task.yield() }
        }

        func interrupt() async throws {}
        func setMode(_ mode: AgentModeID) async throws {
            currentCapabilities.withLock { $0.currentMode = mode }
        }

        func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws {
            currentCapabilities.withLock {
                $0.currentModel = model
                $0.currentEffort = effort
            }
        }

        func close() async {
            let first = state.withLock { state in
                defer { state.closed = true }
                return !state.closed
            }
            guard first else { return }
            emit(.terminated(AgentTermination(reason: .closed)))
            continuation.finish()
        }

        /// CLI が予期せず終わった
        func crash() {
            emit(.terminated(AgentTermination(reason: .exited(1), diagnostics: "boom")))
            continuation.finish()
        }
    }

    final class FakeProvider: AgentProvider {
        struct Calls {
            var started: [AgentSessionConfig] = []
            var resumed: [(AgentSessionID, AgentSessionConfig)] = []
        }

        let id: AgentProviderID = .claudeCode
        let calls = Mutex(Calls())
        let sessions = Mutex<[FakeSession]>([])
        /// 再開で返す ID（nil なら頼まれた ID）
        let resumedID = Mutex<AgentSessionID?>(nil)
        let failure = Mutex<(any Error)?>(nil)
        /// 開始の途中で待つ（開始の最中に閉じる場合を作る）
        let beforeStart = Mutex<(@Sendable () async -> Void)?>(nil)
        private let counter = Mutex(0)

        var lastSession: FakeSession? { sessions.withLock { $0.last } }

        func detect() async -> AgentDetection {
            AgentDetection(provider: id, executable: nil, source: nil, version: nil, compatibility: .unknown, login: .unknown)
        }

        /// 外部の一覧（T69）。nil なら投げる
        let external = Mutex<[AgentSessionSummary]?>([])
        let listedDirectories = Mutex<[URL]>([])

        func listSessions(cwd: URL) async throws -> [AgentSessionSummary] {
            listedDirectories.withLock { $0.append(cwd) }
            guard let external = external.withLock({ $0 }) else { throw TestError() }
            return external
        }

        func startSession(_ config: AgentSessionConfig) async throws -> any AgentSession {
            calls.withLock { $0.started.append(config) }
            if let beforeStart = beforeStart.withLock({ $0 }) { await beforeStart() }
            if let error = failure.withLock({ $0 }) { throw error }
            let number = counter.withLock { value in
                value += 1
                return value
            }
            let session = FakeSession(id: AgentSessionID("session-\(number)"))
            sessions.withLock { $0.append(session) }
            return session
        }

        func resumeSession(_ id: AgentSessionID, config: AgentSessionConfig) async throws -> any AgentSession {
            calls.withLock { $0.resumed.append((id, config)) }
            if let error = failure.withLock({ $0 }) { throw error }
            let session = FakeSession(id: resumedID.withLock { $0 } ?? id)
            sessions.withLock { $0.append(session) }
            return session
        }
    }

    struct FakeHosting: AgentHosting {
        let provider: FakeProvider
        var agentWorkingDirectory: URL { URL(filePath: "/tmp/Project", directoryHint: .isDirectory) }

        func agentProvider(_ id: AgentProviderID) -> (any AgentProvider)? {
            id == .claudeCode ? provider : nil
        }
    }

    final class Documents: TurnDocumentSaving {
        var unsavedDocumentPaths: [WorkspacePath] = []
        /// 保存の途中で呼ぶ（送信の最中に次の送信が来る場合を作る）
        var duringSave: (@MainActor () async -> Void)?
        func saveBeforeAgentMessage() async -> [TurnSaveFailure] {
            if let duringSave {
                self.duringSave = nil
                await duringSave()
            }
            return []
        }
    }

    /// 開けるまで待たせる
    final class Gate: Sendable {
        private let stream: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation

        init() {
            (stream, continuation) = AsyncStream.makeStream()
        }

        func wait() async {
            for await _ in stream { return }
        }

        func open() {
            continuation.finish()
        }
    }

    final class Notifier: TurnNotifying {
        var summaries: [TurnSummary] = []
        var requests: [PermissionRequest] = []
        func turnDidEnd(_ summary: TurnSummary) { summaries.append(summary) }
        func permissionRequested(_ request: PermissionRequest) { requests.append(request) }
    }

    struct TestError: Error {}

    // MARK: 組み立て

    let directory: StateTestDirectory
    let store: AgentSessionStore
    let provider = FakeProvider()
    let documents = Documents()
    let notifier = Notifier()
    var trusted = true
    /// 設定の既定の権限モード（T75）
    var defaultMode: AgentModeID?
    /// 2026-12-03T01:02:03Z
    nonisolated static let date = Date(timeIntervalSince1970: 1_796_259_723)

    init() throws {
        directory = try StateTestDirectory()
        store = AgentSessionStore(directoryURL: directory.url)
    }

    func makeArea() -> AgentArea {
        AgentArea(environment: AgentAreaEnvironment(
            hosting: FakeHosting(provider: provider),
            isTrusted: { [unowned self] in trusted },
            store: store,
            turnEnvironment: { [unowned self] in
                TurnEnvironment(
                    isTrusted: { [unowned self] in trusted },
                    snapshots: { nil },
                    documents: documents,
                    savesBeforeAgentMessage: { true },
                    askAboutUnsavedDocuments: { _ in .cancel },
                    notifier: notifier
                )
            },
            defaultMode: { [unowned self] in defaultMode },
            now: { Self.date }
        ))
    }

    /// 出来事の列の Task が追いつくまで待つ
    func settle(until condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() {
            await Task.yield()
        }
        #expect(condition())
    }

    static let reference = AgentSessionReference(provider: .claudeCode, id: "session-1")

    // MARK: 信頼

    /// 信頼していないワークスペースではセッションを作らない（WS-07）
    @Test func untrustedWorkspaceStartsNoSession() async throws {
        trusted = false
        let area = makeArea()
        do {
            try await area.startNewSession(provider: .claudeCode)
            Issue.record("始まってしまった")
        } catch {
            guard case .untrusted = error else { Issue.record("\(error)"); return }
        }
        #expect(provider.calls.withLock { $0.started.isEmpty })
        #expect(area.session == nil)
    }

    @Test func unavailableProviderIsReported() async throws {
        let area = makeArea()
        do {
            try await area.startNewSession(provider: .codex)
            Issue.record("始まってしまった")
        } catch {
            guard case .providerUnavailable(.codex) = error else { Issue.record("\(error)"); return }
        }
    }

    @Test func startFailureIsReported() async throws {
        provider.failure.withLock { $0 = TestError() }
        let area = makeArea()
        do {
            try await area.startNewSession(provider: .claudeCode)
            Issue.record("始まってしまった")
        } catch {
            guard case .startFailed(let underlying) = error, underlying is TestError else { Issue.record("\(error)"); return }
        }
        #expect(area.session == nil)
        #expect(!area.isStarting)
    }

    // MARK: 開始、送信、記録

    /// 始めると索引に足し、送ると本文と出来事を記録して会話に出す。題名は最初の送信から作る
    @Test func startSendAndRecord() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)

        #expect(area.session == AgentAreaSession(reference: Self.reference, status: .running))
        #expect(area.state == AgentAreaState(session: Self.reference))
        #expect(provider.calls.withLock { $0.started.map(\.workingDirectory.path) } == ["/tmp/Project"])
        let session = try #require(provider.lastSession)

        let turn = try await area.send([.text("直して\n詳しく")])
        #expect(turn == "turn-1")
        #expect(session.prompts == [[.text("直して\n詳しく")]])
        session.emit(.messageChunk(ContentChunk(text: "了解", messageID: "m1")), raw: #"{"type":"stream_event"}"#)
        session.emit(.usage(UsageUpdate(inputTokens: 3)), raw: #"{"type":"result"}"#)
        session.emit(.capabilitiesChanged(AgentCapabilities()))
        session.emit(.turnEnded(turn, .endTurn))
        await settle { notifier.summaries.count == 1 }

        #expect(area.conversation.items.map(\.content) == [
            .userMessage(turn, [.text("直して\n詳しく")]),
            .agentMessage(text: "了解", messageID: "m1"),
            .turnSummary(TurnSummaryRecord(
                turn: turn, stopReason: .endTurn, start: nil, end: nil, comparison: .notRepository, headChanged: false, excluded: []
            )),
        ])
        #expect(area.lastConversationChange == .appended(2))

        await area.close()
        #expect(session.isClosed)
        let transcript = await store.loadTranscript(Self.reference)
        #expect(transcript.records.map(\.entry) == [
            .turnStarted(turn, prompt: [.text("直して\n詳しく")]),
            .messageChunk(ContentChunk(text: "了解", messageID: "m1")),
            // 使用量は raw を残すためだけに書き、raw のない能力の変化は書かない
            .other,
            .turnEnded(turn, .endTurn),
            .turnSummary(TurnSummaryRecord(
                turn: turn, stopReason: .endTurn, start: nil, end: nil, comparison: .notRepository, headChanged: false, excluded: []
            )),
            .terminated(AgentTermination(reason: .closed)),
        ])
        #expect(transcript.records[1].raw?.json == ["type": "stream_event"])
        #expect(transcript.records[2].raw?.json == ["type": "result"])

        let index = await store.loadIndex()
        #expect(index.sessions == [AgentSessionRecord(
            provider: .claudeCode, id: "session-1", title: "直して", createdAt: Self.date, updatedAt: Self.date
        )])
    }

    /// 権限要求を通知し、応答を記録する
    /// 始めると能力を読み、切り替えと `capabilitiesChanged` で変わる。閉じると nil にする（AG-08、AG-09。T67）
    @Test func capabilitiesFollowTheSession() async throws {
        let area = makeArea()
        #expect(area.capabilities == nil)
        try await area.startNewSession(provider: .claudeCode)
        await settle { area.capabilities != nil }
        #expect(area.capabilities?.currentMode == "default")

        try await area.setMode("plan")
        #expect(area.capabilities?.currentMode == "plan")
        try await area.setModel("opus", effort: "high")
        #expect(area.capabilities?.currentModel == "opus")
        #expect(area.capabilities?.currentEffort == "high")

        let session = try #require(provider.lastSession)
        session.emit(.capabilitiesChanged(AgentCapabilities(currentMode: "acceptEdits")))
        await settle { area.capabilities?.currentMode == "acceptEdits" }

        await area.close()
        #expect(area.capabilities == nil)
        await #expect(throws: AgentAreaError.self) { try await area.setMode("default") }
    }

    @Test func permissionRequestsAreNotifiedAndDecisionsRecorded() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        let session = try #require(provider.lastSession)
        _ = try await area.send([.text("ls して")])
        let request = PermissionRequest(
            id: "request-1", toolCall: ToolCall(id: "tool-1", name: "Bash", kind: .execute, title: "ls"), options: [.allowOnce]
        )
        session.emit(.permissionRequest(request))
        await settle { notifier.requests == [request] }

        try await area.respond(to: "request-1", with: .allowOnce)

        #expect(session.responses == [.allowOnce])
        #expect(area.conversation.items.last?.content == .permissionRequest(request, .decided(.allowOnce)))

        // CLI の側で取り下げた要求は「取り下げ」にする
        let withdrawn = PermissionRequest(
            id: "request-2", toolCall: ToolCall(id: "tool-2", name: "Bash", kind: .execute, title: "rm"), options: [.allowOnce]
        )
        session.emit(.permissionRequest(withdrawn))
        session.emit(.permissionRequestResolved("request-2"))
        await settle { area.conversation.items.last?.content == .permissionRequest(withdrawn, .resolved) }
        #expect(area.conversation.items[area.conversation.items.count - 2].content == .permissionRequest(request, .decided(.allowOnce)))
        await area.close()
        let entries = await store.loadTranscript(Self.reference).records.map(\.entry)
        #expect(entries.contains(.permissionDecision("request-1", .allowOnce)))
    }

    /// 送信の最中（保存を待っている間）の送信は断り、先の送信の本文を記録に残す
    @Test func overlappingSendIsRejectedWithoutLosingThePrompt() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        // `prompt` が戻る前に `turnStarted` を記録させる（送信中の本文が使われる）
        provider.lastSession?.afterTurnStarted.withLock { hook in
            hook = {
                for _ in 0..<10_000 {
                    if await MainActor.run(body: { !area.conversation.items.isEmpty }) { return }
                    await Task.yield()
                }
            }
        }
        var overlapping: AgentAreaError?
        documents.duringSave = {
            do {
                try await area.send([.text("二つ目")])
            } catch {
                overlapping = error as? AgentAreaError
            }
        }

        let turn = try await area.send([.text("一つ目")])
        await settle { !area.conversation.items.isEmpty }

        guard case .send(.turnInProgress)? = overlapping else {
            Issue.record("expected turnInProgress, got \(String(describing: overlapping))")
            return
        }
        #expect(provider.lastSession?.prompts == [[.text("一つ目")]])
        #expect(area.conversation.items.first?.content == .userMessage(turn, [.text("一つ目")]))
        await area.close()
    }

    /// 開始の最中に閉じたら、開始が終わるのを待ち、できたセッションを付けずに閉じる
    @Test func closingDuringStartupClosesTheNewSession() async throws {
        let gate = Gate()
        provider.beforeStart.withLock { $0 = { await gate.wait() } }
        let area = makeArea()
        let start = Task { () -> AgentAreaError? in
            do {
                try await area.startNewSession(provider: .claudeCode)
                return nil
            } catch {
                return error as? AgentAreaError
            }
        }
        await settle { provider.calls.withLock { !$0.started.isEmpty } }
        let close = Task { await area.close() }
        for _ in 0..<100 { await Task.yield() }
        gate.open()
        await close.value

        let session = try #require(provider.lastSession)
        #expect(session.isClosed)
        #expect(area.session == nil)
        #expect(area.coordinator == nil)
        guard case .startFailed(let underlying)? = await start.value, underlying is CancellationError else {
            Issue.record("expected the start to fail")
            return
        }
    }

    /// 2 つ目の送信は題名を変えない
    @Test func titleIsKeptAfterTheFirstMessage() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        let session = try #require(provider.lastSession)
        let first = try await area.send([.text("最初")])
        session.emit(.turnEnded(first, .endTurn))
        await settle { notifier.summaries.count == 1 }
        _ = try await area.send([.text("二つ目")])
        await area.close()
        #expect(await store.loadIndex().sessions.map(\.title) == ["最初"])
    }

    // MARK: 復元と再開

    /// 保存した状態から戻すと、記録から会話を出す。CLI は起動しない。次の送信で保存した ID の再開を呼ぶ
    /// 開始と再開は、そのときの設定の既定の権限モードで CLI を起動する（T75。AG-08、SET-06）
    @Test func defaultModeIsReadAtEachStartAndResume() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        defaultMode = "plan"
        try await area.startNewSession(provider: .claudeCode)
        #expect(provider.calls.withLock { $0.started.map(\.mode) } == [nil, "plan"])
        await area.close()

        let resumedArea = makeArea()
        await resumedArea.restore(AgentAreaState(session: Self.reference))
        defaultMode = "acceptEdits"
        _ = try await resumedArea.send([.text("続き")])
        #expect(provider.calls.withLock { $0.resumed.map(\.1.mode) } == ["acceptEdits"])
        await resumedArea.close()
    }

    @Test func restoreThenResumeWithTheSavedID() async throws {
        let recorder = try #require(store.recorder(for: Self.reference))
        recorder.append(TranscriptRecord(date: Self.date, entry: .turnStarted("turn-1", prompt: [.text("前の話")])))
        recorder.append(TranscriptRecord(date: Self.date, entry: .messageChunk(ContentChunk(text: "前の答え"))))
        await store.flush()

        let area = makeArea()
        await area.restore(AgentAreaState(session: Self.reference))

        #expect(area.session == AgentAreaSession(reference: Self.reference, status: .suspended))
        #expect(area.conversation.items.map(\.content) == [
            .userMessage("turn-1", [.text("前の話")]),
            .agentMessage(text: "前の答え", messageID: nil),
        ])
        #expect(provider.calls.withLock { $0.started.isEmpty && $0.resumed.isEmpty })

        let turn = try await area.send([.text("続き")])

        let resumed = provider.calls.withLock { $0.resumed.map { ($0.0, $0.1.workingDirectory.path) } }
        #expect(resumed.map(\.0) == ["session-1"])
        #expect(resumed.map(\.1) == ["/tmp/Project"])
        #expect(area.session?.status == .running)
        await settle { area.conversation.items.count == 3 }
        #expect(area.conversation.items.last?.content == .userMessage(turn, [.text("続き")]))
        await area.close()
        // 記録は同じファイルに続ける
        // 閉じたのでターンは中断として終わり、要約を記録してから終了を記録する
        let entries = await store.loadTranscript(Self.reference).records.map(\.entry)
        #expect(entries.count == 5)
        #expect(entries.dropFirst(2).first == .turnStarted(turn, prompt: [.text("続き")]))
        guard case .turnSummary(let summary) = entries.dropFirst(3).first else {
            Issue.record("\(entries)")
            return
        }
        #expect(summary.stopReason == .cancelled)
        #expect(entries.last == .terminated(AgentTermination(reason: .closed)))
    }

    /// 記録に応答待ちのまま残った権限要求（アプリが異常終了した）は、戻すと片付いたものにする（CLI は動いていない）
    @Test func restoredPendingPermissionsAreResolved() async throws {
        let request = PermissionRequest(id: "perm-1", toolCall: ToolCall(id: "tool-1", name: "Bash", kind: .execute, title: "ls"), options: [.allowOnce])
        let recorder = try #require(store.recorder(for: Self.reference))
        recorder.append(TranscriptRecord(date: Self.date, entry: .permissionRequest(request)))
        await store.flush()
        let area = makeArea()
        await area.restore(AgentAreaState(session: Self.reference))
        #expect(area.conversation.items.map(\.content) == [.permissionRequest(request, .resolved)])

        // 一覧から開いたときも同じ（T69）
        let other = makeArea()
        try await other.openSession(AgentSessionListItem(reference: Self.reference, title: nil, updatedAt: nil, origin: .app))
        #expect(other.conversation.items.map(\.content) == [.permissionRequest(request, .resolved)])
    }

    /// 制限モードでも記録は出すが、再開はしない
    @Test func restoredSessionIsNotResumedWhenUntrusted() async throws {
        trusted = false
        let area = makeArea()
        await area.restore(AgentAreaState(session: Self.reference))
        #expect(area.session?.status == .suspended)
        do {
            _ = try await area.send([.text("続き")])
            Issue.record("送れてしまった")
        } catch {
            guard case .untrusted = error else { Issue.record("\(error)"); return }
        }
        #expect(provider.calls.withLock { $0.resumed.isEmpty })
        #expect(area.session?.status == .suspended)
    }

    /// 再開に失敗したら、元の状態に戻す
    @Test func resumeFailureKeepsTheSavedSession() async throws {
        provider.failure.withLock { $0 = TestError() }
        let area = makeArea()
        await area.restore(AgentAreaState(session: Self.reference))
        do {
            _ = try await area.send([.text("続き")])
            Issue.record("送れてしまった")
        } catch {
            guard case .startFailed = error else { Issue.record("\(error)"); return }
        }
        #expect(area.session?.status == .suspended)
    }

    /// 状態にセッションがなければ何もしない
    @Test func restoringNothing() async {
        let area = makeArea()
        await area.restore(AgentAreaState())
        #expect(area.session == nil)
        do {
            _ = try await area.send([.text("x")])
            Issue.record("送れてしまった")
        } catch {
            guard case .noSession = error else { Issue.record("\(error)"); return }
        }
    }

    /// CLI が終わったら ended にし、次の送信で同じ ID を再開する
    @Test func endedSessionIsResumedOnTheNextMessage() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        let first = try #require(provider.lastSession)
        first.crash()
        await settle { if case .ended = area.session?.status { true } else { false } }
        #expect(area.coordinator == nil)
        #expect(area.conversation.items.last?.content
            == .notice(.sessionTerminated(AgentTermination(reason: .exited(1), diagnostics: "boom"))))

        _ = try await area.send([.text("もう一度")])
        #expect(provider.calls.withLock { $0.resumed.map(\.0) } == ["session-1"])
        #expect(area.session?.status == .running)
        await area.close()
    }

    /// 再開で別の ID が返ったら、それを今のセッションにして索引に足す
    @Test func resumedSessionWithAnotherID() async throws {
        provider.resumedID.withLock { $0 = "session-9" }
        let area = makeArea()
        await area.restore(AgentAreaState(session: Self.reference))
        _ = try await area.send([.text("続き")])
        #expect(area.state.session == AgentSessionReference(provider: .claudeCode, id: "session-9"))
        await area.close()
        #expect(await store.loadIndex().sessions.map(\.id) == ["session-9"])
        #expect(await store.loadTranscript(AgentSessionReference(provider: .claudeCode, id: "session-9")).records.count == 3)
    }

    /// 新しいセッションを始めると、前のセッションを閉じ、会話を空にする
    @Test func newSessionReplacesTheCurrentOne() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        let first = try #require(provider.lastSession)
        _ = try await area.send([.text("一つ目")])
        await settle { !area.conversation.items.isEmpty }

        try await area.startNewSession(provider: .claudeCode)

        #expect(first.isClosed)
        #expect(area.state.session?.id == "session-2")
        #expect(area.conversation.items.isEmpty)
        await area.close()
        #expect(await store.loadIndex().sessions.map(\.id) == ["session-1", "session-2"])
    }

    // MARK: 一覧と開く（T69。AG-10、WS-05）

    /// 索引と外部の一覧を併せ、同じセッションは 1 つにし、更新日時の新しい順に並べる
    @Test func mergeCombinesTheIndexAndTheExternalList() {
        let day: TimeInterval = 86_400
        let index = [
            AgentSessionRecord(provider: .claudeCode, id: "app-old", title: "古い", createdAt: Self.date, updatedAt: Self.date),
            AgentSessionRecord(provider: .claudeCode, id: "both", title: nil, createdAt: Self.date, updatedAt: Self.date + day),
            AgentSessionRecord(provider: .claudeCode, id: "app-new", title: "新しい", createdAt: Self.date, updatedAt: Self.date + 3 * day),
        ]
        let external = [
            // アプリで使った後にターミナルで続けた。日時は新しいほう、題名は索引になければ外部のもの
            AgentSessionSummary(id: "both", provider: .claudeCode, title: "  外で続けた\n2 行目", updatedAt: Self.date + 4 * day),
            AgentSessionSummary(id: "external", provider: .claudeCode, title: String(repeating: "長", count: 100), updatedAt: Self.date + 2 * day),
            AgentSessionSummary(id: "undated-b", provider: .claudeCode, title: nil, updatedAt: nil),
            AgentSessionSummary(id: "undated-a", provider: .claudeCode, title: "日時なし", updatedAt: nil),
        ]
        let items = AgentSessionList.merge(index: index, external: external)
        #expect(items.map(\.reference.id) == ["both", "app-new", "external", "app-old", "undated-a", "undated-b"])
        #expect(items[0] == AgentSessionListItem(
            reference: AgentSessionReference(provider: .claudeCode, id: "both"), title: "外で続けた", updatedAt: Self.date + 4 * day, origin: .app
        ))
        #expect(items.map(\.origin) == [.app, .app, .external, .app, .external, .external])
        #expect(items[2].title == String(repeating: "長", count: AgentSessionRecord.titleLimit) + "…")
        // 索引の日時のほうが新しければ索引のもの
        let later = AgentSessionList.merge(
            index: [AgentSessionRecord(provider: .claudeCode, id: "both", title: "題", createdAt: Self.date, updatedAt: Self.date + day)],
            external: [AgentSessionSummary(id: "both", provider: .claudeCode, title: "外", updatedAt: Self.date)]
        )
        #expect(later == [AgentSessionListItem(
            reference: AgentSessionReference(provider: .claudeCode, id: "both"), title: "題", updatedAt: Self.date + day, origin: .app
        )])
    }

    /// 一覧は作業ディレクトリでプロバイダに尋ねる。外部の一覧が失敗したら索引だけにする。CLI は起動しない
    @Test func listSessionsUsesTheIndexAndTheProvider() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        _ = try await area.send([.text("アプリの話")])
        await store.flush()
        provider.external.withLock { $0 = [AgentSessionSummary(id: "outside", provider: .claudeCode, title: "外の話", updatedAt: Self.date + 60)] }

        let items = await area.listSessions(provider: .claudeCode)
        #expect(items.map(\.title) == ["外の話", "アプリの話"])
        #expect(items.map(\.origin) == [.external, .app])
        #expect(provider.listedDirectories.withLock { $0.map(\.path) } == ["/tmp/Project"])
        // ほかのプロバイダの索引は出さない
        #expect(await area.listSessions(provider: .codex).isEmpty)

        provider.external.withLock { $0 = nil }
        #expect(await area.listSessions(provider: .claudeCode).map(\.title) == ["アプリの話"])
        #expect(provider.calls.withLock { $0.started.count == 1 && $0.resumed.isEmpty })
        await area.close()
    }

    /// アプリのセッションを開くと、今のセッションを閉じ、記録から会話を出す。CLI は次の送信で再開する
    @Test func openingAnAppSessionShowsItsConversation() async throws {
        let area = makeArea()
        try await area.startNewSession(provider: .claudeCode)
        _ = try await area.send([.text("一つ目")])
        await settle { !area.conversation.items.isEmpty }
        try await area.startNewSession(provider: .claudeCode)
        let second = try #require(provider.lastSession)
        await store.flush()

        let items = await area.listSessions(provider: .claudeCode)
        let first = try #require(items.first { $0.reference == Self.reference })
        try await area.openSession(first)

        #expect(second.isClosed)
        #expect(area.session == AgentAreaSession(reference: Self.reference, status: .suspended))
        #expect(area.conversation.items.map(\.content).first == .userMessage("turn-1", [.text("一つ目")]))
        #expect(area.lastConversationChange == ConversationChange.none)
        #expect(area.coordinator == nil)
        #expect(provider.calls.withLock { $0.resumed.isEmpty })

        // 同じセッションをもう一度開いても何もしない
        try await area.openSession(first)
        #expect(area.session?.status == .suspended)

        _ = try await area.send([.text("続き")])
        #expect(provider.calls.withLock { $0.resumed.map(\.0) } == ["session-1"])
        await area.close()
        let entries = await store.loadTranscript(Self.reference).records.map(\.entry)
        #expect(entries.contains(.turnStarted("turn-1", prompt: [.text("続き")])))
        #expect(await store.loadIndex().sessions.map(\.id) == ["session-1", "session-2"])
    }

    /// 外部のセッションを開くと、会話は空のまま索引に足す（M11）。送ると同じ ID で再開し、題名は変えない
    @Test func openingAnExternalSessionAddsItToTheIndex() async throws {
        let area = makeArea()
        let item = AgentSessionListItem(
            reference: AgentSessionReference(provider: .claudeCode, id: "outside"), title: "外の話", updatedAt: Self.date - 60, origin: .external
        )
        try await area.openSession(item)
        #expect(area.session == AgentAreaSession(reference: item.reference, status: .suspended))
        #expect(area.conversation.items.isEmpty)
        await store.flush()
        #expect(await store.loadIndex().sessions == [AgentSessionRecord(
            provider: .claudeCode, id: "outside", title: "外の話", createdAt: Self.date - 60, updatedAt: Self.date - 60
        )])

        _ = try await area.send([.text("アプリで続ける")])
        #expect(provider.calls.withLock { $0.resumed.map(\.0) } == ["outside"])
        await area.close()
        let record = try #require(await store.loadIndex().sessions.first)
        #expect(record.title == "外の話")
        #expect(record.updatedAt == Self.date)
        #expect(await store.loadTranscript(item.reference).records.first?.entry
            == .turnStarted("turn-1", prompt: [.text("アプリで続ける")]))
    }

    /// 信頼していなければ開かない。開始の最中は断る
    @Test func openingIsRejectedWhenUntrustedOrBusy() async throws {
        let item = AgentSessionListItem(
            reference: AgentSessionReference(provider: .claudeCode, id: "outside"), title: nil, updatedAt: nil, origin: .external
        )
        trusted = false
        let area = makeArea()
        do {
            try await area.openSession(item)
            Issue.record("開いてしまった")
        } catch {
            guard case .untrusted = error else { Issue.record("\(error)"); return }
        }
        #expect(area.session == nil)

        trusted = true
        let gate = Gate()
        provider.beforeStart.withLock { $0 = { await gate.wait() } }
        let starting = Task { try await area.startNewSession(provider: .claudeCode) }
        await settle { area.isStarting }
        do {
            try await area.openSession(item)
            Issue.record("開いてしまった")
        } catch {
            guard case .busy = error else { Issue.record("\(error)"); return }
        }
        gate.open()
        try await starting.value
        #expect(area.state.session?.id == "session-1")
        await area.close()
        #expect(await store.loadIndex().sessions.map(\.id) == ["session-1"])
    }
}
