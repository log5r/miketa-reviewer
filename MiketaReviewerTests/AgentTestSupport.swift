import AgentKit
import Foundation
import Synchronization
import WorkspaceKit

/// エージェントの対話パネルのテストの偽物（T64）。ユーザーの `claude` を起動しない
enum AgentTestSupport {
    /// 出来事を手で流せるセッション
    final class FakeSession: AgentSession {
        let id: AgentSessionID
        let events: AsyncStream<AgentEvent>
        private let continuation: AsyncStream<AgentEvent>.Continuation
        private let state = Mutex<(turns: Int, prompts: [[PromptContent]], closed: Bool)>((0, [], false))

        init(id: AgentSessionID) {
            self.id = id
            (events, continuation) = AsyncStream.makeStream()
        }

        var prompts: [[PromptContent]] { state.withLock { $0.prompts } }
        var isClosed: Bool { state.withLock { $0.closed } }

        func emit(_ kind: AgentEvent.Kind) {
            continuation.yield(AgentEvent(kind))
        }

        /// 能力（T67）。モードとモデルの切り替えはここを変え、`setModel` の呼び出しを覚える
        let currentCapabilities = Mutex(AgentCapabilities())
        let responses = Mutex<[PermissionDecision]>([])
        let modelChanges = Mutex<[(AgentModelID, ReasoningEffort?)]>([])
        var capabilities: AgentCapabilities { get async { currentCapabilities.withLock { $0 } } }

        func prompt(_ content: [PromptContent]) async throws -> TurnID {
            let turn = state.withLock { state in
                state.turns += 1
                state.prompts.append(content)
                return TurnID("turn-\(state.turns)")
            }
            emit(.turnStarted(turn))
            return turn
        }

        func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws {
            responses.withLock { $0.append(decision) }
            emit(.permissionRequestResolved(request))
        }
        let interruptCount = Mutex(0)
        func interrupt() async throws {
            interruptCount.withLock { $0 += 1 }
        }
        func setMode(_ mode: AgentModeID) async throws {
            currentCapabilities.withLock { $0.currentMode = mode }
        }

        func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws {
            modelChanges.withLock { $0.append((model, effort)) }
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
    }

    final class FakeProvider: AgentProvider {
        let id: AgentProviderID = .claudeCode
        let detection: Mutex<AgentDetection>
        let sessions = Mutex<[FakeSession]>([])
        let detectCount = Mutex(0)
        /// 開始と再開で受けた指定（T75。既定の権限モード）
        let configs = Mutex<[AgentSessionConfig]>([])
        /// 始めたセッションの能力（T67）
        let sessionCapabilities = Mutex(AgentCapabilities())
        /// 探す前に呼ぶ（探している間の操作を試すために待たせる）
        let beforeDetect = Mutex<(@Sendable () async -> Void)?>(nil)

        init(detection: AgentDetection = FakeProvider.usable) {
            self.detection = Mutex(detection)
        }

        static let usable = AgentDetection(
            provider: .claudeCode, executable: URL(filePath: "/usr/local/bin/claude"), source: .path,
            version: AgentVersion([2, 1, 337]), compatibility: .verified, login: .loggedIn
        )

        var lastSession: FakeSession? { sessions.withLock { $0.last } }

        func detect() async -> AgentDetection {
            detectCount.withLock { $0 += 1 }
            if let hook = beforeDetect.withLock({ $0 }) {
                await hook()
            }
            return detection.withLock { $0 }
        }

        /// 外部の一覧（T69）
        let external = Mutex<[AgentSessionSummary]>([])

        func listSessions(cwd: URL) async throws -> [AgentSessionSummary] { external.withLock { $0 } }

        func startSession(_ config: AgentSessionConfig) async throws -> any AgentSession {
            configs.withLock { $0.append(config) }
            let session = sessions.withLock { sessions in
                let session = FakeSession(id: AgentSessionID("session-\(sessions.count + 1)"))
                sessions.append(session)
                return session
            }
            let capabilities = sessionCapabilities.withLock { $0 }
            session.currentCapabilities.withLock { $0 = capabilities }
            return session
        }

        func resumeSession(_ id: AgentSessionID, config: AgentSessionConfig) async throws -> any AgentSession {
            configs.withLock { $0.append(config) }
            let session = FakeSession(id: id)
            sessions.withLock { $0.append(session) }
            return session
        }
    }

    struct FakeHosting: AgentHosting {
        let provider: FakeProvider?
        var agentWorkingDirectory: URL { URL(filePath: "/tmp/Project", directoryHint: .isDirectory) }

        func agentProvider(_ id: AgentProviderID) -> (any AgentProvider)? {
            id == .claudeCode ? provider : nil
        }
    }

    /// メインアクターで待っている処理を進める（実時間では待たない）
    @MainActor
    static func settle(_ times: Int = 50) async {
        for _ in 0..<times {
            await Task.yield()
        }
    }
}
