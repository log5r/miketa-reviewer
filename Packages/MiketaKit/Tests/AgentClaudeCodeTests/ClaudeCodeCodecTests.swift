import AgentClaudeCode
import AgentKit
import Foundation
import Testing

/// コーデック（設計書 6.6。T58）。実際の CLI の記録を固定例にする
struct ClaudeCodeCodecTests {
    // MARK: 受け取ったものを読む

    /// 記録の受け取った行を、経路で分けてから読む。応答は捨て、要求と通知を順に並べる
    static func decode(_ fixture: ClaudeCodeFixture) -> [Decoded] {
        let routing = ClaudeCodeRouting()
        var result: [Decoded] = []
        for line in fixture.outputs {
            guard let value = line.json else {
                result.append(.unreadable)
                continue
            }
            switch routing.classify(value) {
            case .request:
                result.append(.request(ClaudeCodeCodec.decodeControlRequest(value)))
            case .response(let id):
                result.append(.response(id, ClaudeCodeCodec.decodeControlResponse(RawMessage(line.data))))
            case .notification:
                result += ClaudeCodeCodec.decodeNotification(value).map(Decoded.message)
            case nil:
                result.append(.unreadable)
            }
        }
        return result
    }

    enum Decoded: Hashable {
        case message(ClaudeCodeMessage)
        case request(ClaudeCodeControlRequest)
        case response(MessageID, Result<JSONValue, ClaudeCodeControlError>)
        case unreadable

        var event: AgentEvent.Kind? {
            if case .message(.event(let event)) = self { event } else { nil }
        }

        var permission: ClaudeCodePermissionRequest? {
            if case .request(.permission(let request)) = self { request } else { nil }
        }

        var turnResult: ClaudeCodeTurnResult? {
            if case .message(.turnResult(let result)) = self { result } else { nil }
        }
    }

    static func messageText(_ decoded: [Decoded]) -> String {
        decoded.compactMap { item -> String? in
            if case .messageChunk(let chunk) = item.event { chunk.text } else { nil }
        }.joined()
    }

    static func toolCalls(_ decoded: [Decoded]) -> [ToolCall] {
        decoded.compactMap { if case .toolCall(let call) = $0.event { call } else { nil } }
    }

    static func toolCallUpdates(_ decoded: [Decoded]) -> [ToolCallUpdate] {
        decoded.compactMap { if case .toolCallUpdate(let update) = $0.event { update } else { nil } }
    }

    @Test(arguments: ClaudeCodeFixture.names)
    func everyRecordedLineIsRoutedAndRead(name: String) throws {
        let fixture = try ClaudeCodeFixture(name)
        #expect(fixture.cliVersion == "2.1.337")
        let decoded = Self.decode(fixture)
        #expect(!decoded.contains(.unreadable))
        // 記録した版の CLI が送る種類は、すべて知っている
        #expect(!decoded.contains(.message(.unknown)))
        // どの記録も system/init と result を含む
        #expect(decoded.contains { if case .message(.sessionInitialized) = $0 { true } else { false } })
        #expect(decoded.contains { $0.turnResult != nil })
    }

    @Test func textTurnStreamsTheMessageAndEnds() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("text"))
        #expect(Self.messageText(decoded) == "こんにちは、世界")
        let chunks = decoded.compactMap { if case .messageChunk(let chunk) = $0.event { chunk } else { nil } }
        #expect(chunks.allSatisfy { $0.messageID == "msg_011ChihYHzC6qfq3Qra3D739" })
        let result = try #require(decoded.compactMap(\.turnResult).first)
        #expect(result.stopReason == .endTurn)
        #expect(result.usage?.outputTokens == 10)
        #expect(result.usage?.costUSD ?? 0 > 0)
        #expect(result.sessionID == "55315299-1453-40dc-a35d-e79249d4c70d")
        // 初期化の応答
        guard case .response(let id, .success(let response)) = decoded.first(where: {
            if case .response = $0 { true } else { false }
        }) else {
            Issue.record("The initialize response is missing")
            return
        }
        #expect(id == .string("req_1"))
        let initSystem = decoded.compactMap { if case .message(.sessionInitialized(let value)) = $0 { value } else { nil } }.first
        let capabilities = ClaudeCodeCodec.capabilities(
            initializeResponse: response,
            systemInit: initSystem,
            options: ClaudeCodeLaunchOptions(model: "haiku")
        )
        #expect(capabilities.currentMode == "default")
        #expect(capabilities.modes.map(\.id.rawValue) == ["default", "acceptEdits", "plan", "auto", "dontAsk", "bypassPermissions"])
        #expect(capabilities.modes.filter(\.skipsPermissionPrompts).map(\.id) == ["auto", "bypassPermissions"])
        #expect(capabilities.models.map(\.id.rawValue) == ["default", "opus", "fable", "sonnet", "haiku"])
        #expect(capabilities.models.last?.efforts == ["low", "medium", "high", "xhigh", "max"])
        #expect(capabilities.currentModel == "haiku")
        #expect(capabilities.slashCommands.contains("simplify"))
        #expect(initSystem?.cliVersion == AgentVersion([2, 1, 337]))
        #expect(initSystem?.model == "claude-haiku-5-5")
    }

    @Test func toolCallsAndBashPermissionAreRead() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("tools"))
        let calls = Self.toolCalls(decoded)
        #expect(calls.map(\.name) == ["Read", "ToolSearch", "ToolSearch", "Bash"])
        let read = calls[0]
        #expect(read.kind == .read)
        #expect(read.title == "/Users/user/project/README.md")
        #expect(read.locations == [ToolCallLocation(path: "/Users/user/project/README.md")])
        #expect(calls[1].kind == .other)
        #expect(calls[3].kind == .execute)
        #expect(calls[3].title == "mkdir -p out && touch out/x.txt && ls -l out/x.txt")

        let permissions = decoded.compactMap(\.permission)
        #expect(permissions.count == 1)
        let bash = try #require(permissions.first)
        #expect(bash.toolName == "Bash")
        #expect(bash.request.toolCall.id == calls[3].id)
        #expect(bash.request.options == [.allowOnce, .allowAlways, .rejectOnce])

        let updates = Self.toolCallUpdates(decoded)
        #expect(updates.map(\.id) == calls.map(\.id))
        #expect(updates.allSatisfy { $0.status == .completed })
        #expect(updates.first?.content == [.text("1\t# Sample\n2\t\n3\tHello world.\n4\t")])
    }

    @Test func editAndWritePermissionsCarryTheProposedEdits() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("edit-write"))
        let permissions = decoded.compactMap(\.permission)
        #expect(permissions.map(\.toolName) == ["Edit", "Write"])
        #expect(permissions[0].request.proposedEdit == .replace(
            path: "/Users/user/project/a.txt", oldString: "apple", newString: "banana", replaceAll: false
        ))
        #expect(permissions[1].request.proposedEdit == .write(path: "/Users/user/project/b.txt", content: "new file\n"))
        #expect(permissions[0].request.toolCall.kind == .edit)
        #expect(permissions[0].request.toolCall.locations == [ToolCallLocation(path: "/Users/user/project/a.txt")])
        #expect(permissions[0].suggestions == [["type": "setMode", "mode": "acceptEdits", "destination": "session"]])
        #expect(permissions[0].request.id == "996e6cf9-9949-4696-97e8-4bbd1da2453f")

        // 許可した Edit は完了し、拒否した Write は失敗になる
        let updates = Self.toolCallUpdates(decoded)
        #expect(updates.map(\.status) == [.completed, .failed])
        #expect(updates[1].content == [.text("Do not create new files. Only edit existing ones.")])
        #expect(decoded.compactMap(\.turnResult).first?.stopReason == .endTurn)
    }

    @Test func replaceAllEditIsRead() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("edit-all"))
        let edit = try #require(decoded.compactMap(\.permission).first?.request.proposedEdit)
        #expect(edit == .replace(path: "/Users/user/project/a.txt", oldString: "cherry", newString: "grape", replaceAll: true))
    }

    @Test func interruptedTurnEndsAsCancelledAndTheSessionContinues() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("interrupt"))
        let results = decoded.compactMap(\.turnResult)
        #expect(results.map(\.stopReason) == [.cancelled, .endTurn])
        #expect(Self.messageText(decoded) == "onestill here")
        // 中断の要求への応答
        #expect(decoded.contains(.response(.string("req_2"), .success(["still_queued": []]))))
    }

    @Test func controlResponsesAreRead() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("controls"))
        #expect(decoded.contains(.response(.string("req_2"), .success(["mode": "acceptEdits"]))))
        #expect(decoded.contains(.response(.string("req_3"), .success(["model": "claude-haiku-4-5"]))))
        #expect(decoded.contains(.response(.string("req_4"), .failure(ClaudeCodeControlError(
            message: "Cannot set permission mode: must be one of acceptEdits, auto, bypassPermissions, default, dontAsk, plan",
            code: "invalid_mode"
        )))))
    }

    @Test func maxTurnsEndsTheTurnWithMaxTurnRequests() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("max-turns"))
        #expect(decoded.compactMap(\.turnResult).map(\.stopReason) == [.maxTurnRequests])
        // Bash は利用者の設定で許可されていて、権限要求は来ない
        #expect(decoded.compactMap(\.permission).isEmpty)
        #expect(Self.toolCalls(decoded).map(\.title) == ["echo one", "echo two"])
    }

    @Test func thinkingIsStreamedWithTheFlag() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("thinking"))
        let thought = decoded.compactMap { if case .thoughtChunk(let chunk) = $0.event { chunk.text } else { nil } }.joined()
        #expect(thought.contains("sheep"))
        #expect(!Self.messageText(decoded).isEmpty)
    }

    @Test func emptyThinkingWithoutTheFlagIsIgnored() throws {
        let decoded = Self.decode(try ClaudeCodeFixture("edit-write"))
        #expect(!decoded.contains { if case .thoughtChunk = $0.event { true } else { false } })
    }

    // MARK: 未知のもの

    @Test func unknownMessagesAndFieldsDoNotStopReading() {
        #expect(ClaudeCodeCodec.decodeNotification(["type": "brand_new_type", "x": 1]) == [.unknown])
        #expect(ClaudeCodeCodec.decodeNotification(["no_type": true]) == [.unknown])
        #expect(ClaudeCodeCodec.decodeNotification([
            "type": "stream_event", "event": ["type": "future_event"],
        ]) == [.unknown])
        #expect(ClaudeCodeCodec.decodeNotification([
            "type": "stream_event",
            "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "a", "new_field": [1]]],
            "api_message_id": "m",
            "another": "field",
        ]) == [.event(.messageChunk(ContentChunk(text: "a", messageID: "m")))])
        #expect(ClaudeCodeCodec.decodeNotification(["type": "system", "subtype": "future_subtype"]) == [.ignored])
        #expect(ClaudeCodeCodec.decodeControlRequest([
            "type": "control_request", "request_id": "x", "request": ["subtype": "hook_callback"],
        ]) == .unsupported(subtype: "hook_callback"))
        #expect(ClaudeCodeRouting().classify(["no": "type"]) == nil)
        #expect(ClaudeCodeRouting().classify(["type": "control_request"]) == nil)
    }

    @Test func todoWriteBecomesAPlan() {
        // 記録した版（2.1.337）の利用者の環境では TodoWrite を使えなかったので、文書の形で確かめる
        let messages = ClaudeCodeCodec.decodeNotification([
            "type": "assistant",
            "message": ["content": [[
                "type": "tool_use", "id": "toolu_1", "name": "TodoWrite",
                "input": ["todos": [
                    ["content": "Check README", "status": "completed", "activeForm": "Checking README"],
                    ["content": "Say hello", "status": "in_progress", "activeForm": "Saying hello"],
                    ["content": "Later", "status": "pending", "activeForm": "Later"],
                ]],
            ]]],
        ])
        #expect(messages == [.event(.plan(AgentPlan(entries: [
            .init(content: "Check README", status: .completed),
            .init(content: "Say hello", status: .inProgress),
            .init(content: "Later", status: .pending),
        ])))])
    }

    @Test func cancelledPermissionRequestIsResolved() {
        #expect(ClaudeCodeCodec.decodeNotification(["type": "control_cancel_request", "request_id": "abc"])
            == [.event(.permissionRequestResolved("abc"))])
    }

    @Test(arguments: [
        ("error_during_execution", "aborted_tools", StopReason.cancelled),
        ("error_during_execution", "api_error", StopReason.error(message: "boom")),
        ("success", "completed", StopReason.endTurn),
    ])
    func resultSubtypesMapToStopReasons(subtype: String, terminal: String, expected: StopReason) {
        let messages = ClaudeCodeCodec.decodeNotification([
            "type": "result", "subtype": .string(subtype), "terminal_reason": .string(terminal), "errors": ["boom"],
        ])
        guard case .turnResult(let result) = messages.first else {
            Issue.record("Expected a turn result")
            return
        }
        #expect(result.stopReason == expected)
    }

    @Test func resultStopReasonsForSuccess() {
        func stopReason(_ reason: String) -> StopReason? {
            guard case .turnResult(let result) = ClaudeCodeCodec.decodeNotification([
                "type": "result", "subtype": "success", "stop_reason": .string(reason),
            ]).first else { return nil }
            return result.stopReason
        }
        #expect(stopReason("max_tokens") == .maxTokens)
        #expect(stopReason("refusal") == .refusal)
        #expect(stopReason("end_turn") == .endTurn)
    }
}
