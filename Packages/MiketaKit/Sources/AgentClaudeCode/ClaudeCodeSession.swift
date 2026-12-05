import AgentKit
import Foundation
import os
import ProcessKit

/// セッションの操作の失敗（設計書 6.7）
public enum ClaudeCodeSessionError: Error, Sendable, Hashable {
    /// `claude` が見つからない
    case executableNotFound
    /// `claude` が最低版より古い（AG-22）
    case versionTooOld(installed: AgentVersion, minimum: AgentVersion)
    /// 起動して初期化の応答を待つ間に、CLI が終わった
    case startFailed(AgentTermination)
    /// 初期化の応答が時間内に来なかった。CLI は終えた
    case startTimedOut(diagnostics: String?)
    /// ターン中は送れない（計画 3 の M6）
    case turnInProgress
    /// 応答を待っていない権限要求（応答済み、取り下げ済み、知らない ID）
    case unknownPermissionRequest(PermissionRequestID)
    /// CLI が制御要求を断った
    case controlFailed(ClaudeCodeControlError)
    /// セッションはもう閉じた、または CLI が終わった
    case closed
}

/// Claude Code のセッション（設計書 6.7）。`claude` のプロセス 1 つと、その上の `JSONLineChannel` を持つ。
///
/// - 出来事の列は、受け取った順に出す。ターンの開始（`turnStarted`）は送信の前に出し、`result` を受け取ったら
///   使用量と `turnEnded` を出す。
/// - CLI が終わったら（閉じた、異常終了した）、待っている権限要求を捨て、`terminated` を出して列を終える。
///   ターン中に終わったときも `turnEnded` は出さない（`terminated` がターンの終わりを兼ねる）。
public actor ClaudeCodeSession: AgentSession {
    /// 終わり方の指定
    public struct Timing: Sendable, Hashable {
        /// 初期化の応答を待つ時間
        public var initializeTimeout: Duration
        /// 閉じるときと、標準出力が閉じた後に、TERM から KILL までに待つ時間
        public var terminationGrace: Duration

        public init(initializeTimeout: Duration = .seconds(60), terminationGrace: Duration = .seconds(3)) {
            self.initializeTimeout = initializeTimeout
            self.terminationGrace = terminationGrace
        }
    }

    public nonisolated let id: AgentSessionID
    public nonisolated let events: AsyncStream<AgentEvent>
    private let eventContinuation: AsyncStream<AgentEvent>.Continuation
    private let process: any LongRunningProcess
    private let channel: JSONLineChannel
    private let options: ClaudeCodeLaunchOptions
    private let timing: Timing

    private var currentCapabilities: AgentCapabilities
    private var currentTurn: TurnID?
    /// 応答を待っている権限要求。値は制御要求の ID と、応答を作るのに要る内容
    private var pendingPermissions: [PermissionRequestID: (MessageID, ClaudeCodePermissionRequest)] = [:]
    private var requestCounter = 0
    private var isClosing = false
    private var isTerminated = false
    private var readTask: Task<Void, Never>?

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit", category: "AgentClaudeCode.session")

    public var capabilities: AgentCapabilities {
        currentCapabilities
    }

    /// 起動した `claude` の上にセッションを作り、初期化を終えて返す。失敗したら CLI を終えて投げる
    static func start(
        id: AgentSessionID,
        process: any LongRunningProcess,
        options: ClaudeCodeLaunchOptions,
        timing: Timing
    ) async throws -> ClaudeCodeSession {
        let session = ClaudeCodeSession(id: id, process: process, options: options, timing: timing)
        try await session.initialize()
        return session
    }

    private init(id: AgentSessionID, process: any LongRunningProcess, options: ClaudeCodeLaunchOptions, timing: Timing) {
        self.id = id
        self.process = process
        self.options = options
        self.timing = timing
        channel = JSONLineChannel(transport: ProcessLineTransport(process: process), routing: ClaudeCodeRouting())
        (events, eventContinuation) = AsyncStream.makeStream()
        currentCapabilities = ClaudeCodeCodec.capabilities(initializeResponse: nil, systemInit: nil, options: options)
    }

    // MARK: 開始

    private func initialize() async throws {
        let channel = channel
        readTask = Task {
            for await message in channel.incoming {
                await self.handle(message)
            }
            await self.finish()
        }
        await channel.start()

        let requestID = nextRequestID()
        let timeout = timing.initializeTimeout
        let response: RawMessage?
        do {
            response = try await withThrowingTaskGroup(of: RawMessage?.self) { group in
                group.addTask {
                    try await channel.request(id: .string(requestID), ClaudeCodeCodec.initializeRequest(id: requestID))
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
        } catch {
            // CLI が初期化の前に終わった
            isClosing = true
            _ = await process.terminate(grace: timing.terminationGrace)
            await readTask?.value
            let status = await process.waitUntilExit()
            throw ClaudeCodeSessionError.startFailed(AgentTermination(
                reason: Self.reason(for: status),
                diagnostics: await diagnostics()
            ))
        }
        guard let response else {
            Self.logger.error("The initialize request timed out")
            isClosing = true
            _ = await process.terminate(grace: timing.terminationGrace)
            await readTask?.value
            throw ClaudeCodeSessionError.startTimedOut(diagnostics: await diagnostics())
        }
        switch ClaudeCodeCodec.decodeControlResponse(response) {
        case .success(let value):
            currentCapabilities = ClaudeCodeCodec.capabilities(initializeResponse: value, systemInit: nil, options: options)
        case .failure(let error):
            // 初期化を断られても発言は受け付ける（計画 3 の D10）。候補のない能力のまま続ける
            Self.logger.error("The initialize request failed: \(error.message, privacy: .public)")
        }
    }

    // MARK: AgentSession

    public func prompt(_ content: [PromptContent]) async throws -> TurnID {
        guard !isClosing, !isTerminated else { throw ClaudeCodeSessionError.closed }
        guard currentTurn == nil else { throw ClaudeCodeSessionError.turnInProgress }
        let turn = TurnID(UUID().uuidString)
        currentTurn = turn
        emit(.turnStarted(turn))
        do {
            try await channel.send(ClaudeCodeCodec.userMessage(content))
        } catch {
            if currentTurn == turn {
                currentTurn = nil
                emit(.turnEnded(turn, .error(message: nil)))
            }
            throw ClaudeCodeSessionError.closed
        }
        return turn
    }

    public func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws {
        guard !isClosing, !isTerminated else { throw ClaudeCodeSessionError.closed }
        guard let (requestID, permission) = pendingPermissions.removeValue(forKey: request) else {
            throw ClaudeCodeSessionError.unknownPermissionRequest(request)
        }
        emit(.permissionRequestResolved(request))
        do {
            try await channel.send(ClaudeCodeCodec.permissionResponse(requestID: requestID, decision: decision, for: permission))
        } catch {
            throw ClaudeCodeSessionError.closed
        }
    }

    public func interrupt() async throws {
        guard currentTurn != nil else { return }
        _ = try await control { ClaudeCodeCodec.interruptRequest(id: $0) }
    }

    public func setMode(_ mode: AgentModeID) async throws {
        _ = try await control { ClaudeCodeCodec.setPermissionModeRequest(id: $0, mode: mode) }
        currentCapabilities.currentMode = mode
        emit(.capabilitiesChanged(currentCapabilities))
    }

    public func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws {
        _ = try await control { ClaudeCodeCodec.setModelRequest(id: $0, model: model) }
        currentCapabilities.currentModel = model
        if let effort {
            do {
                _ = try await control { ClaudeCodeCodec.setEffortRequest(id: $0, effort: effort) }
                currentCapabilities.currentEffort = effort
            } catch {
                emit(.capabilitiesChanged(currentCapabilities))
                throw error
            }
        }
        emit(.capabilitiesChanged(currentCapabilities))
    }

    /// プロセスグループに TERM を送って CLI を終え（子孫のプロセスも終わる）、`terminated(.closed)` を出す
    public func close() async {
        guard !isClosing, !isTerminated else {
            await readTask?.value
            return
        }
        isClosing = true
        _ = await process.terminate(grace: timing.terminationGrace)
        await channel.close()
        await readTask?.value
    }

    // MARK: 制御要求

    private func nextRequestID() -> String {
        requestCounter += 1
        return "miketa_\(requestCounter)"
    }

    private func control(_ makeRequest: (String) -> Data) async throws -> JSONValue {
        guard !isClosing, !isTerminated else { throw ClaudeCodeSessionError.closed }
        let requestID = nextRequestID()
        let response: RawMessage
        do {
            response = try await channel.request(id: .string(requestID), makeRequest(requestID))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ClaudeCodeSessionError.closed
        }
        switch ClaudeCodeCodec.decodeControlResponse(response) {
        case .success(let value):
            return value
        case .failure(let error):
            throw ClaudeCodeSessionError.controlFailed(error)
        }
    }

    // MARK: 受信

    private func handle(_ message: IncomingMessage) async {
        switch message {
        case .notification(let value, let raw):
            handleNotification(value, raw: raw)
        case .request(let requestID, let value, let raw):
            switch ClaudeCodeCodec.decodeControlRequest(value) {
            case .permission(let permission):
                pendingPermissions[permission.request.id] = (requestID, permission)
                emit(.permissionRequest(permission.request), raw: raw)
            case .unsupported(let subtype):
                Self.logger.info("Unsupported control request: \(subtype ?? "unknown", privacy: .public)")
                emit(.unknown, raw: raw)
                let response = ClaudeCodeCodec.errorResponse(
                    requestID: requestID,
                    message: "Unsupported control request: \(subtype ?? "unknown")"
                )
                try? await channel.send(response)
            }
        case .unknown(let raw):
            emit(.unknown, raw: raw)
        }
    }

    private func handleNotification(_ value: JSONValue, raw: RawMessage) {
        // 1 つのメッセージから複数の出来事ができたら、最初の出来事だけが raw を持つ（設計書 6.2）
        var pendingRaw: RawMessage? = raw
        func emitOnce(_ kind: AgentEvent.Kind) {
            emit(kind, raw: pendingRaw)
            pendingRaw = nil
        }
        for message in ClaudeCodeCodec.decodeNotification(value) {
            switch message {
            case .event(let kind):
                if case .permissionRequestResolved(let request) = kind,
                   pendingPermissions.removeValue(forKey: request) == nil {
                    continue
                }
                emitOnce(kind)
            case .sessionInitialized(let info):
                if info.sessionID != id {
                    Self.logger.error("The CLI reported a different session ID")
                }
                var capabilities = currentCapabilities
                if let mode = info.permissionMode {
                    capabilities.currentMode = mode
                }
                if capabilities.slashCommands.isEmpty {
                    capabilities.slashCommands = info.slashCommands
                }
                if capabilities != currentCapabilities {
                    currentCapabilities = capabilities
                    emitOnce(.capabilitiesChanged(capabilities))
                }
            case .turnResult(let result):
                if let usage = result.usage {
                    emitOnce(.usage(usage))
                }
                if let turn = currentTurn {
                    currentTurn = nil
                    emitOnce(.turnEnded(turn, result.stopReason))
                } else {
                    Self.logger.info("Received a result outside a turn")
                }
            case .ignored:
                break
            case .unknown:
                emitOnce(.unknown)
            }
        }
    }

    /// 標準出力が閉じた（CLI が終わった、閉じた、送受信が失敗した）。終了を見届けて `terminated` を出す
    private func finish() async {
        let status = await waitForExit()
        isTerminated = true
        pendingPermissions.removeAll()
        currentTurn = nil
        let termination = AgentTermination(
            reason: isClosing ? .closed : Self.reason(for: status),
            diagnostics: isClosing ? nil : await diagnostics()
        )
        emit(.terminated(termination))
        eventContinuation.finish()
    }

    /// 自分で終わるのを `terminationGrace` だけ待ち、終わらなければ TERM（と KILL）で終える
    private func waitForExit() async -> TerminationStatus {
        let process = process
        let grace = timing.terminationGrace
        let terminator = Task {
            try await Task.sleep(for: grace)
            _ = await process.terminate(grace: grace)
        }
        let status = await process.waitUntilExit()
        terminator.cancel()
        return status
    }

    private func diagnostics() async -> String? {
        let tail = await process.standardErrorTail()
        let text = String(decoding: tail.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func reason(for status: TerminationStatus) -> AgentTermination.Reason {
        switch status {
        case .exited(let code): .exited(code)
        case .signaled(let signal): .signaled(signal)
        }
    }

    private func emit(_ kind: AgentEvent.Kind, raw: RawMessage? = nil) {
        eventContinuation.yield(AgentEvent(kind, raw: raw))
    }
}
