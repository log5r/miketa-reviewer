import AgentKit
import Foundation
import GitKit
import Synchronization
import Testing
import WorkspaceKit

/// 送信からターンの終わりまで（設計 6.4。T62。RV-01、AG-11、AG-13、ED-08、WS-07）
@MainActor
final class TurnCoordinatorTests {
    // MARK: 偽物

    /// 偽物をまたいだ呼び出しの順
    final class CallLog: Sendable {
        private let storage = Mutex<[String]>([])
        func append(_ entry: String) { storage.withLock { $0.append(entry) } }
        var entries: [String] { storage.withLock { $0 } }
    }

    struct FakeError: Error, Equatable, CustomStringConvertible {
        var name: String
        var description: String { "FakeError(\(name))" }
    }

    final class FakeSession: AgentSession {
        struct State {
            var turnCount = 0
            var promptError: FakeError?
            var prompts: [[PromptContent]] = []
        }

        let id: AgentSessionID = "session-1"
        let log: CallLog
        private let state = Mutex(State())
        /// `prompt` が戻る前に呼ぶ（戻る前にターンの終わりが届く場合を作る）
        let beforeReturn: (@Sendable (TurnID) async -> Void)?

        init(log: CallLog, promptError: FakeError? = nil, beforeReturn: (@Sendable (TurnID) async -> Void)? = nil) {
            self.log = log
            self.beforeReturn = beforeReturn
            state.withLock { $0.promptError = promptError }
        }

        var prompts: [[PromptContent]] { state.withLock { $0.prompts } }

        var capabilities: AgentCapabilities { get async { AgentCapabilities() } }
        var events: AsyncStream<AgentEvent> { AsyncStream { $0.finish() } }

        func prompt(_ content: [PromptContent]) async throws -> TurnID {
            log.append("prompt")
            let result: Result<TurnID, FakeError> = state.withLock { state in
                if let error = state.promptError { return .failure(error) }
                state.turnCount += 1
                state.prompts.append(content)
                return .success(TurnID("turn-\(state.turnCount)"))
            }
            let turn = try result.get()
            await beforeReturn?(turn)
            return turn
        }

        func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws {}
        func interrupt() async throws {}
        func setMode(_ mode: AgentModeID) async throws {}
        func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws {}
        func close() async {}
    }

    final class FakeSnapshots: SnapshotStore {
        struct State {
            var count = 0
            var failingKinds: Set<SnapshotKind> = []
            var failsChanges = false
            var heads: [ObjectID?] = []
            var excluded: [SnapshotExclusion] = []
            var changes: [TreeChange] = []
            var recorded: [Snapshot] = []
            var compared: [(Snapshot, Snapshot)] = []
        }

        let log: CallLog
        let state = Mutex(State())
        /// 記録の前に呼ぶ（記録の途中に出来事が届く場合を作る）
        let beforeRecord = Mutex<(@Sendable (SnapshotKind) async -> Void)?>(nil)

        init(log: CallLog) {
            self.log = log
        }

        func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot {
            log.append("record \(kind.rawValue) \(scope.component)")
            if let beforeRecord = beforeRecord.withLock({ $0 }) {
                await beforeRecord(kind)
            }
            return try state.withLock { state in
                if state.failingKinds.contains(kind) { throw FakeError(name: "record \(kind.rawValue)") }
                state.count += 1
                let head = state.heads.isEmpty ? TurnCoordinatorTests.objectID(1) : state.heads.removeFirst()
                let snapshot = Snapshot(
                    refName: "refs/miketa/wt/\(scope.component)/\(state.count)-\(kind.rawValue)",
                    commit: TurnCoordinatorTests.objectID(100 + state.count),
                    kind: kind,
                    scope: scope,
                    excluded: kind == .turnEnd ? state.excluded : [],
                    head: head
                )
                state.recorded.append(snapshot)
                return snapshot
            }
        }

        func changes(from start: Snapshot, to end: Snapshot) async throws -> [TreeChange] {
            log.append("changes")
            return try state.withLock { state in
                if state.failsChanges { throw FakeError(name: "changes") }
                state.compared.append((start, end))
                return state.changes
            }
        }

        func list(scope: SnapshotScope) async throws -> [Snapshot] {
            state.withLock { $0.recorded.filter { $0.scope == scope } }
        }
    }

    final class FakeDocuments: TurnDocumentSaving {
        let log: CallLog
        var unsavedDocumentPaths: [WorkspacePath] = []
        var failures: [TurnSaveFailure] = []

        init(log: CallLog) {
            self.log = log
        }

        func saveBeforeAgentMessage() async -> [TurnSaveFailure] {
            log.append("save")
            if failures.isEmpty { unsavedDocumentPaths = [] }
            return failures
        }
    }

    final class FakeNotifier: TurnNotifying {
        let log: CallLog
        var summaries: [TurnSummary] = []
        var requests: [PermissionRequest] = []

        init(log: CallLog) {
            self.log = log
        }

        func turnDidEnd(_ summary: TurnSummary) {
            log.append("notify turn end")
            summaries.append(summary)
        }

        func permissionRequested(_ request: PermissionRequest) {
            log.append("notify permission")
            requests.append(request)
        }
    }

    /// 送信の途中でターンの終わりを渡すための入れ物
    @MainActor
    final class Holder {
        var coordinator: TurnCoordinator?
        var sendErrors: [TurnSendError] = []
        func deliver(_ event: AgentEvent) async {
            await coordinator?.handle(event)
        }
        func trySend() async {
            do {
                _ = try await coordinator?.send(TurnCoordinatorTests.message)
            } catch {
                sendErrors.append(error)
            }
        }
    }

    // MARK: 組み立て

    nonisolated static func objectID(_ n: Int) -> ObjectID {
        ObjectID(hex: String(repeating: "0", count: 40 - String(n, radix: 16).count) + String(n, radix: 16))!
    }

    static let change = TreeChange(
        kind: .modified, oldPath: RepoPath("a.txt"), newPath: RepoPath("a.txt"),
        oldMode: .regular, newMode: .regular, oldID: objectID(7), newID: objectID(8)
    )

    let log = CallLog()
    let documents: FakeDocuments
    let notifier: FakeNotifier
    let snapshots: FakeSnapshots
    var trusted = true
    var savesBeforeAgentMessage = true
    var choice: UnsavedDocumentsChoice = .saveAndSend
    var asked: [[WorkspacePath]] = []

    init() {
        documents = FakeDocuments(log: log)
        notifier = FakeNotifier(log: log)
        snapshots = FakeSnapshots(log: log)
    }

    func makeCoordinator(
        session: FakeSession? = nil,
        repository: Bool = true
    ) -> (TurnCoordinator, FakeSession) {
        let session = session ?? FakeSession(log: log)
        let trusted = trusted
        let saves = savesBeforeAgentMessage
        let choice = choice
        let environment = TurnEnvironment(
            isTrusted: { trusted },
            snapshots: { [snapshots] in repository ? snapshots : nil },
            documents: documents,
            savesBeforeAgentMessage: { saves },
            askAboutUnsavedDocuments: { [self] paths in
                log.append("ask")
                asked.append(paths)
                return choice
            },
            notifier: notifier
        )
        return (TurnCoordinator(session: session, environment: environment), session)
    }

    static let message: [PromptContent] = [.text("直して")]

    static func path(_ string: String) -> WorkspacePath {
        WorkspacePath(string)!
    }

    // MARK: 順序と要約

    /// 保存 → 開始時の記録 → 送信。終わりで終了時の記録 → 比較 → 通知。範囲はセッション
    @Test func sendAndEndRunInOrder() async throws {
        documents.unsavedDocumentPaths = [Self.path("a.txt")]
        snapshots.state.withLock { $0.changes = [Self.change] }
        let (coordinator, session) = makeCoordinator()

        let turn = try await coordinator.send(Self.message)

        #expect(turn == "turn-1")
        #expect(coordinator.currentTurn == turn)
        #expect(session.prompts == [Self.message])
        #expect(log.entries == ["save", "record turn-start session-1", "prompt"])

        await coordinator.handle(AgentEvent(.turnEnded(turn, .endTurn)))

        #expect(coordinator.currentTurn == nil)
        #expect(log.entries == [
            "save", "record turn-start session-1", "prompt",
            "record turn-end session-1", "changes", "notify turn end",
        ])
        let summary = try #require(coordinator.lastSummary)
        #expect(notifier.summaries == [summary])
        #expect(summary.turn == turn)
        #expect(summary.stopReason == .endTurn)
        #expect(summary.start?.kind == .turnStart)
        #expect(summary.end?.kind == .turnEnd)
        #expect(summary.comparison == .compared([Self.change]))
        #expect(summary.changes == [Self.change])
        #expect(!summary.headChanged)
        let compared = snapshots.state.withLock { $0.compared }
        #expect(compared.count == 1)
        #expect(compared.first?.0 == summary.start && compared.first?.1 == summary.end)
    }

    /// 次のターンも送れる。終わっていないほかのターンの終わりは無視する
    @Test func anotherTurnCanFollow() async throws {
        let (coordinator, _) = makeCoordinator()
        let first = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.turnEnded("other", .endTurn)))
        #expect(coordinator.currentTurn == first)
        await coordinator.handle(AgentEvent(.turnEnded(first, .endTurn)))

        let second = try await coordinator.send(Self.message)
        #expect(second == "turn-2")
        await coordinator.handle(AgentEvent(.turnEnded(second, .maxTokens)))
        #expect(notifier.summaries.map(\.turn) == [first, second])
        #expect(notifier.summaries.map(\.stopReason) == [.endTurn, .maxTokens])
    }

    /// ターンの間に HEAD が変わったら注意を出す。除いた未追跡ファイルは終了時の記録のもの
    @Test func headChangeAndExclusionsAreReported() async throws {
        let exclusion = SnapshotExclusion(path: RepoPath("big.bin"), reason: .tooLarge(size: 1 << 30))
        snapshots.state.withLock { state in
            state.heads = [Self.objectID(1), Self.objectID(2)]
            state.excluded = [exclusion]
        }
        let (coordinator, _) = makeCoordinator()
        let turn = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.turnEnded(turn, .endTurn)))

        let summary = try #require(coordinator.lastSummary)
        #expect(summary.headChanged)
        #expect(summary.excluded == [exclusion])
    }

    /// 中断とエラーで終わっても、終了時の記録と比較をする
    @Test(arguments: [StopReason.cancelled, .error(message: "API error"), .refusal])
    func turnEndIsRecordedHoweverTheTurnEnds(reason: StopReason) async throws {
        let (coordinator, _) = makeCoordinator()
        let turn = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.turnEnded(turn, reason)))

        #expect(log.entries.suffix(3) == ["record turn-end session-1", "changes", "notify turn end"])
        #expect(coordinator.lastSummary?.stopReason == reason)
        #expect(coordinator.lastSummary?.comparison == .compared([]))
    }

    /// CLI がターンの途中で終わったら、エラーとして終わらせる。閉じたのなら中断として扱う
    @Test func terminationDuringATurnEndsIt() async throws {
        let (coordinator, _) = makeCoordinator()
        let turn = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.terminated(AgentTermination(reason: .exited(1), diagnostics: "panic: boom"))))

        #expect(coordinator.currentTurn == nil)
        #expect(coordinator.lastSummary?.turn == turn)
        #expect(coordinator.lastSummary?.stopReason == .error(message: "panic: boom"))
        #expect(log.entries.contains("record turn-end session-1"))

        let second = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.terminated(AgentTermination(reason: .closed))))
        #expect(coordinator.lastSummary?.turn == second)
        #expect(coordinator.lastSummary?.stopReason == .cancelled)

        // ターンの外での終了では何もしない
        await coordinator.handle(AgentEvent(.terminated(AgentTermination(reason: .closed))))
        #expect(notifier.summaries.count == 2)
    }

    /// `prompt` が戻る前にターンの終わりが届いても、戻った後に処理する
    @Test func endArrivingBeforePromptReturnsIsHandled() async throws {
        let holder = Holder()
        let session = FakeSession(log: log, beforeReturn: { turn in
            await holder.deliver(AgentEvent(.turnEnded(turn, .endTurn)))
        })
        let (coordinator, _) = makeCoordinator(session: session)
        holder.coordinator = coordinator

        let turn = try await coordinator.send(Self.message)

        #expect(coordinator.currentTurn == nil)
        #expect(coordinator.lastSummary?.turn == turn)
        #expect(coordinator.lastSummary?.start != nil)
        #expect(log.entries == [
            "save", "record turn-start session-1", "prompt",
            "record turn-end session-1", "changes", "notify turn end",
        ])
    }

    /// 終了時の記録の途中は、まだターン中として扱う。送れず、同じターンの終わりと CLI の終了を重ねて処理しない
    @Test func turnStaysBusyUntilTheEndIsRecorded() async throws {
        let holder = Holder()
        let (coordinator, _) = makeCoordinator()
        holder.coordinator = coordinator
        let turn = try await coordinator.send(Self.message)
        snapshots.beforeRecord.withLock { hook in
            hook = { kind in
                guard kind == .turnEnd else { return }
                await holder.trySend()
                await holder.deliver(AgentEvent(.turnEnded(turn, .endTurn)))
                await holder.deliver(AgentEvent(.terminated(AgentTermination(reason: .exited(1), diagnostics: "late"))))
            }
        }

        await coordinator.handle(AgentEvent(.turnEnded(turn, .endTurn)))

        #expect(holder.sendErrors.count == 1)
        if case .turnInProgress? = holder.sendErrors.first {} else {
            Issue.record("expected turnInProgress, got \(holder.sendErrors)")
        }
        #expect(coordinator.currentTurn == nil)
        #expect(notifier.summaries.map(\.stopReason) == [.endTurn])
        #expect(log.entries.filter { $0.hasPrefix("record turn-end") }.count == 1)
        snapshots.beforeRecord.withLock { $0 = nil }
        let second = try await coordinator.send(Self.message)
        #expect(second == "turn-2")
    }

    /// `prompt` が戻る前に CLI が終わっても、戻った後にターンを終わらせる
    @Test func terminationBeforePromptReturnsEndsTheTurn() async throws {
        let holder = Holder()
        let session = FakeSession(log: log, beforeReturn: { _ in
            await holder.deliver(AgentEvent(.terminated(AgentTermination(reason: .exited(1), diagnostics: "panic: boom"))))
        })
        let (coordinator, _) = makeCoordinator(session: session)
        holder.coordinator = coordinator

        let turn = try await coordinator.send(Self.message)

        #expect(coordinator.currentTurn == nil)
        #expect(coordinator.lastSummary?.turn == turn)
        #expect(coordinator.lastSummary?.stopReason == .error(message: "panic: boom"))
        #expect(log.entries.suffix(3) == ["record turn-end session-1", "changes", "notify turn end"])
    }

    /// `prompt` が戻る前にターンの終わりと CLI の終了の両方が届いたら、ターンの終わりを使う
    @Test func earlyEndWinsOverEarlyTermination() async throws {
        let holder = Holder()
        let session = FakeSession(log: log, beforeReturn: { turn in
            await holder.deliver(AgentEvent(.turnEnded(turn, .endTurn)))
            await holder.deliver(AgentEvent(.terminated(AgentTermination(reason: .closed))))
        })
        let (coordinator, _) = makeCoordinator(session: session)
        holder.coordinator = coordinator

        _ = try await coordinator.send(Self.message)

        #expect(notifier.summaries.map(\.stopReason) == [.endTurn])
    }

    /// 送れなかった送信の途中に届いた CLI の終了は、次の送信に持ち越さない
    @Test func earlyTerminationIsDroppedWhenPromptFails() async throws {
        let holder = Holder()
        let failing = FakeSession(log: log, promptError: FakeError(name: "closed"))
        let (coordinator, _) = makeCoordinator(session: failing)
        holder.coordinator = coordinator
        snapshots.beforeRecord.withLock { hook in
            hook = { kind in
                guard kind == .turnStart else { return }
                await holder.deliver(AgentEvent(.terminated(AgentTermination(reason: .closed))))
            }
        }

        await #expect(throws: TurnSendError.self) {
            try await coordinator.send(Self.message)
        }
        #expect(coordinator.currentTurn == nil)
        #expect(notifier.summaries.isEmpty)
    }

    // MARK: 送らないとき

    /// 信頼されていないワークスペースでは何もしない（WS-07）
    @Test func untrustedWorkspaceDoesNothing() async throws {
        trusted = false
        let (coordinator, session) = makeCoordinator()
        do {
            try await coordinator.send(Self.message)
            Issue.record("送れてしまった")
        } catch {
            guard case .untrusted = error else { Issue.record("\(error)"); return }
        }
        #expect(log.entries.isEmpty)
        #expect(session.prompts.isEmpty)
    }

    /// ターン中は送れない
    @Test func cannotSendDuringATurn() async throws {
        let (coordinator, session) = makeCoordinator()
        _ = try await coordinator.send(Self.message)
        do {
            try await coordinator.send(Self.message)
            Issue.record("送れてしまった")
        } catch {
            guard case .turnInProgress = error else { Issue.record("\(error)"); return }
        }
        #expect(session.prompts.count == 1)
    }

    /// 保存できなかった文書があれば送らない（ED-08）
    @Test func saveFailureBlocksSending() async throws {
        let failure = TurnSaveFailure(path: Self.path("conflict.txt"), result: .conflict)
        documents.unsavedDocumentPaths = [Self.path("conflict.txt")]
        documents.failures = [failure]
        let (coordinator, session) = makeCoordinator()
        do {
            try await coordinator.send(Self.message)
            Issue.record("送れてしまった")
        } catch {
            guard case .saveFailed(let failures) = error else { Issue.record("\(error)"); return }
            #expect(failures == [failure])
        }
        #expect(log.entries == ["save"])
        #expect(session.prompts.isEmpty)
        #expect(coordinator.currentTurn == nil)
    }

    /// 開始時の記録に失敗したら送らない。利用者が選べばスナップショットなしで送り、要約は「記録しなかった」
    @Test func snapshotFailureBlocksUntilSentWithoutSnapshot() async throws {
        snapshots.state.withLock { $0.failingKinds = [.turnStart] }
        let (coordinator, session) = makeCoordinator()
        do {
            try await coordinator.send(Self.message)
            Issue.record("送れてしまった")
        } catch {
            guard case .snapshotFailed(let underlying) = error else { Issue.record("\(error)"); return }
            #expect(underlying as? FakeError == FakeError(name: "record turn-start"))
        }
        #expect(session.prompts.isEmpty)

        let turn = try await coordinator.send(Self.message, withoutSnapshot: true)
        await coordinator.handle(AgentEvent(.turnEnded(turn, .endTurn)))

        #expect(log.entries == [
            "save", "record turn-start session-1",
            "save", "prompt", "notify turn end",
        ])
        let summary = try #require(coordinator.lastSummary)
        #expect(summary.comparison == .notRecorded)
        #expect(summary.start == nil && summary.end == nil)
        #expect(!summary.headChanged)
    }

    /// エージェントが受け付けなければ、ターンは始まらない
    @Test func promptFailureLeavesNoTurn() async throws {
        let session = FakeSession(log: log, promptError: FakeError(name: "prompt"))
        let (coordinator, _) = makeCoordinator(session: session)
        do {
            try await coordinator.send(Self.message)
            Issue.record("送れてしまった")
        } catch {
            guard case .promptFailed(let underlying) = error else { Issue.record("\(error)"); return }
            #expect(underlying as? FakeError == FakeError(name: "prompt"))
        }
        #expect(coordinator.currentTurn == nil)
        #expect(notifier.summaries.isEmpty)
    }

    // MARK: 保存の設定（M7）

    /// 送信の前の保存を切っていて未保存の文書があれば尋ねる
    @Test(arguments: [UnsavedDocumentsChoice.saveAndSend, .sendWithoutSaving, .cancel])
    func unsavedDocumentsAreAskedAboutWhenSavingIsOff(choice: UnsavedDocumentsChoice) async throws {
        savesBeforeAgentMessage = false
        self.choice = choice
        documents.unsavedDocumentPaths = [Self.path("a.txt"), Self.path("b.txt")]
        let (coordinator, session) = makeCoordinator()

        let result: Result<TurnID, TurnSendError>
        do {
            result = .success(try await coordinator.send(Self.message))
        } catch {
            result = .failure(error)
        }

        #expect(asked == [[Self.path("a.txt"), Self.path("b.txt")]])
        switch choice {
        case .saveAndSend:
            #expect(log.entries == ["ask", "save", "record turn-start session-1", "prompt"])
            #expect(session.prompts.count == 1)
        case .sendWithoutSaving:
            #expect(log.entries == ["ask", "record turn-start session-1", "prompt"])
            #expect(session.prompts.count == 1)
        case .cancel:
            guard case .failure(.cancelled) = result else { Issue.record("\(result)"); return }
            #expect(log.entries == ["ask"])
            #expect(session.prompts.isEmpty)
        }
    }

    /// 保存を切っていても、未保存の文書がなければ尋ねない
    @Test func nothingIsAskedWithoutUnsavedDocuments() async throws {
        savesBeforeAgentMessage = false
        let (coordinator, _) = makeCoordinator()
        _ = try await coordinator.send(Self.message)
        #expect(log.entries == ["record turn-start session-1", "prompt"])
    }

    // MARK: リポジトリでない、記録の失敗

    /// Git リポジトリでなければ記録しない。要約は「リポジトリでない」
    @Test func nonRepositoryRecordsNothing() async throws {
        let (coordinator, _) = makeCoordinator(repository: false)
        let turn = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.turnEnded(turn, .endTurn)))
        #expect(log.entries == ["save", "prompt", "notify turn end"])
        #expect(coordinator.lastSummary?.comparison == .notRepository)
        #expect(coordinator.lastSummary?.changes == [])
    }

    /// 終了時の記録か比較に失敗しても、ターンは終わり、要約で知らせる
    @Test func turnEndFailureIsReportedInTheSummary() async throws {
        snapshots.state.withLock { $0.failingKinds = [.turnEnd] }
        let (coordinator, _) = makeCoordinator()
        let turn = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.turnEnded(turn, .endTurn)))
        #expect(coordinator.currentTurn == nil)
        #expect(coordinator.lastSummary?.comparison == .failed("FakeError(record turn-end)"))
        #expect(coordinator.lastSummary?.end == nil)
        #expect(coordinator.lastSummary?.headChanged == false)

        snapshots.state.withLock { state in
            state.failingKinds = []
            state.failsChanges = true
        }
        let second = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.turnEnded(second, .endTurn)))
        #expect(coordinator.lastSummary?.comparison == .failed("FakeError(changes)"))
    }

    // MARK: 権限要求

    /// 権限要求を通知する（AG-11）
    @Test func permissionRequestsAreNotified() async throws {
        let (coordinator, _) = makeCoordinator()
        let request = PermissionRequest(
            id: "request-1",
            toolCall: ToolCall(id: "tool-1", name: "Bash", kind: .execute, title: "ls"),
            options: [.allowOnce, .rejectOnce]
        )
        _ = try await coordinator.send(Self.message)
        await coordinator.handle(AgentEvent(.permissionRequest(request)))
        await coordinator.handle(AgentEvent(.messageChunk(ContentChunk(text: "…"))))
        #expect(notifier.requests == [request])
        #expect(coordinator.currentTurn != nil)
    }
}
