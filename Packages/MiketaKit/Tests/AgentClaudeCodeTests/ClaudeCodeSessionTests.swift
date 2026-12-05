import AgentClaudeCode
import AgentKit
import Foundation
import ProcessKit
import Testing

/// プロバイダとセッション（設計書 6.7。T59）。`FakeAgentCLI` に記録を再生させ、プロセスの経路まで含めて確かめる
@Suite(.timeLimit(.minutes(1)))
struct ClaudeCodeSessionTests {
    @Test func oneTurnWithPermissionsAllowedAndRejected() async throws {
        let fake = try FakeAgent(replaying: try ClaudeCodeFixture("edit-write"))
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        var reader = EventReader(session)

        let capabilities = await session.capabilities
        #expect(capabilities.models.map(\.id.rawValue).contains("haiku"))
        #expect(capabilities.currentMode == "default")
        #expect(capabilities.showsThinking)

        let turn = try await session.prompt([.text("Edit and write")])
        #expect(await reader.next { $0 == .turnStarted(turn) } != nil)

        let edit = try #require(await reader.next { $0.permissionRequest != nil }?.permissionRequest)
        #expect(edit.toolCall.name == "Edit")
        #expect(edit.options == [.allowOnce, .allowAlways, .rejectOnce])
        // 同じ要求に 2 回は応えられない
        try await session.respond(to: edit.id, with: .allowOnce)
        await #expect(throws: ClaudeCodeSessionError.unknownPermissionRequest(edit.id)) {
            try await session.respond(to: edit.id, with: .allowOnce)
        }

        let write = try #require(await reader.next { $0.permissionRequest != nil }?.permissionRequest)
        #expect(write.toolCall.name == "Write")
        try await session.respond(to: write.id, with: .reject(always: false, reason: "Only edit existing files."))

        let ended = await reader.next(where: \.isTurnEnded)
        #expect(ended == .turnEnded(turn, .endTurn))
        #expect(reader.seen.contains(.permissionRequestResolved(edit.id)))
        #expect(reader.seen.contains { if case .usage = $0 { true } else { false } })
        let updates = reader.seen.compactMap { if case .toolCallUpdate(let update) = $0 { update.status } else { nil } }
        #expect(updates == [.completed, .failed])
        // system/init の権限モードとコマンドは初期化の応答と同じなので、能力は変わらない
        #expect(!reader.seen.contains { if case .capabilitiesChanged = $0 { true } else { false } })

        await session.close()
        #expect(await reader.next(where: \.isTerminated) == .terminated(AgentTermination(reason: .closed)))

        // CLI が受け取ったもの
        let received = fake.received
        #expect(received.map { $0["type"]?.stringValue } == ["control_request", "user", "control_response", "control_response"])
        #expect(received[0]["request"]?["subtype"] == "initialize")
        #expect(received[1]["message"]?["content"] == "Edit and write")
        #expect(received[2]["response"]?["response"]?["behavior"] == "allow")
        #expect(received[3]["response"]?["response"] == ["behavior": "deny", "message": "Only edit existing files."])
        #expect(received[3]["response"]?["request_id"]?.stringValue == write.id.rawValue)

        // 起動引数と作業ディレクトリ（仕様 4.6）
        let arguments = fake.arguments
        #expect(arguments.starts(with: ClaudeCodeCodec.arguments(ClaudeCodeLaunchOptions())))
        #expect(arguments.suffix(2) == ["--session-id", session.id.rawValue])
        #expect(arguments.contains("--thinking-display"))
        #expect(!arguments.contains("--setting-sources"))   // AG-15
        // 一時ディレクトリは /var（/private/var へのリンク）の下にある
        #expect(fake.currentDirectory?.hasSuffix(fake.workingDirectory.path(percentEncoded: false).trimmingSuffix("/")) == true)
    }

    @Test func interruptEndsTheTurnAndTheSessionContinues() async throws {
        let fake = try FakeAgent(replaying: try ClaudeCodeFixture("interrupt"))
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        var reader = EventReader(session)

        let first = try await session.prompt([.text("Count")])
        await reader.next { if case .messageChunk = $0 { true } else { false } }
        try await session.interrupt()
        #expect(await reader.next(where: \.isTurnEnded) == .turnEnded(first, .cancelled))

        let second = try await session.prompt([.text("Still there?")])
        #expect(await reader.next(where: \.isTurnEnded) == .turnEnded(second, .endTurn))
        // ターンの外の中断は何もしない
        try await session.interrupt()
        await session.close()
        await reader.drain()
        #expect(fake.received.filter { $0["request"]?["subtype"] == "interrupt" }.count == 1)
    }

    @Test func modeAndModelSwitches() async throws {
        let fake = try FakeAgent(replaying: try ClaudeCodeFixture("controls"))
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        var reader = EventReader(session)

        try await session.setMode("acceptEdits")
        #expect(await session.capabilities.currentMode == "acceptEdits")
        try await session.setModel("claude-haiku-4-5", effort: nil)
        #expect(await session.capabilities.currentModel == "claude-haiku-4-5")
        await #expect(throws: ClaudeCodeSessionError.self) {
            try await session.setMode("no-such-mode")
        }
        #expect(await session.capabilities.currentMode == "acceptEdits")

        let turn = try await session.prompt([.text("Reply")])
        #expect(await reader.next(where: \.isTurnEnded) == .turnEnded(turn, .endTurn))
        let changes = reader.seen.compactMap { if case .capabilitiesChanged(let value) = $0 { value.currentModel } else { nil } }
        #expect(changes.first == "default")
        #expect(changes.contains("claude-haiku-4-5"))
        await session.close()
    }

    @Test func cliExitingMidTurnTerminatesWithTheStandardErrorTail() async throws {
        let fake = try FakeAgent(steps: [
            ["expect": "control_request:initialize"],
            ["send": ["type": "control_response", "response": ["subtype": "success", "request_id": "$request_id", "response": [:]]]],
            ["expect": "user"],
            ["send": [
                "type": "stream_event", "api_message_id": "m1",
                "event": ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "partial"]],
            ]],
            ["stderr": "API Error: overloaded"],
            ["exit": 3],
        ])
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        var reader = EventReader(session)
        let turn = try await session.prompt([.text("Go")])
        let terminated = await reader.next(where: \.isTerminated)
        #expect(terminated == .terminated(AgentTermination(reason: .exited(3), diagnostics: "API Error: overloaded")))
        #expect(reader.seen.first == .turnStarted(turn))
        #expect(reader.seen.contains(.messageChunk(ContentChunk(text: "partial", messageID: "m1"))))
        #expect(!reader.seen.contains { $0.isTurnEnded })
        // 列は終わっている
        #expect(await reader.next { _ in true } == nil)
        await #expect(throws: ClaudeCodeSessionError.closed) {
            try await session.prompt([.text("Again")])
        }
    }

    @Test func promptDuringATurnIsRejected() async throws {
        let fake = try FakeAgent(steps: [
            ["expect": "control_request:initialize"],
            ["send": ["type": "control_response", "response": ["subtype": "success", "request_id": "$request_id"]]],
        ])
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        _ = try await session.prompt([.text("First")])
        await #expect(throws: ClaudeCodeSessionError.turnInProgress) {
            try await session.prompt([.text("Second")])
        }
        await session.close()
    }

    @Test func unsupportedControlRequestsGetAnErrorResponse() async throws {
        let fake = try FakeAgent(steps: [
            ["expect": "control_request:initialize"],
            ["send": ["type": "control_response", "response": ["subtype": "success", "request_id": "$request_id"]]],
            ["send": ["type": "control_request", "request_id": "hook_1", "request": ["subtype": "hook_callback"]]],
            ["expect": "control_response:error"],
            ["exit": 0],
        ])
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        var reader = EventReader(session)
        #expect(await reader.next(where: \.isTerminated) == .terminated(AgentTermination(reason: .exited(0))))
        #expect(reader.seen.contains(.unknown))
        let response = try #require(fake.received.last)
        #expect(response["response"]?["request_id"] == "hook_1")
        #expect(response["response"]?["subtype"] == "error")
    }

    @Test func resumePassesTheSessionID() async throws {
        let fake = try FakeAgent(steps: [
            ["expect": "control_request:initialize"],
            ["send": ["type": "control_response", "response": ["subtype": "success", "request_id": "$request_id"]]],
        ])
        defer { fake.remove() }
        let session = try await fake.provider(version: nil).resumeSession("0f8e2c1a-session", config: fake.config)
        #expect(session.id == "0f8e2c1a-session")
        await session.close()
        let arguments = fake.arguments
        #expect(arguments.suffix(2) == ["--resume", "0f8e2c1a-session"])
        #expect(!arguments.contains("--session-id"))
        // 版が分からなければ思考のフラグを付けない
        #expect(!arguments.contains("--thinking-display"))
        #expect(await session.capabilities.showsThinking == false)
    }

    // MARK: 起動と終了

    @Test func startFailsWhenTheCLIExitsBeforeInitializing() async throws {
        let fake = try FakeAgent(steps: [["stderr": "Invalid API key · Please run /login"], ["exit": 1]])
        defer { fake.remove() }
        await #expect(throws: ClaudeCodeSessionError.startFailed(AgentTermination(
            reason: .exited(1),
            diagnostics: "Invalid API key · Please run /login"
        ))) {
            _ = try await fake.provider().startSession(fake.config)
        }
    }

    @Test func startTimesOutAndEndsTheCLI() async throws {
        let fake = try FakeAgent(steps: [["expect": "control_request:initialize"], ["spawnChild": true], ["sleep": 30]])
        defer { fake.remove() }
        let provider = try fake.provider(timing: .init(initializeTimeout: .milliseconds(500), terminationGrace: .seconds(1)))
        await #expect(throws: ClaudeCodeSessionError.startTimedOut(diagnostics: nil)) {
            _ = try await provider.startSession(fake.config)
        }
        try await expectEnded(try #require(fake.childPID))
    }

    @Test(arguments: [false, true])
    func closeEndsTheProcessGroup(ignoresTerm: Bool) async throws {
        let fake = try FakeAgent(steps: [
            ["expect": "control_request:initialize"],
            ["send": ["type": "control_response", "response": ["subtype": "success", "request_id": "$request_id"]]],
            ["spawnChild": true],
            ignoresTerm ? ["ignoreTerm": true] : ["sleep": 0],
            ["sleep": 30],
        ])
        defer { fake.remove() }
        let provider = try fake.provider(timing: .init(initializeTimeout: .seconds(10), terminationGrace: .milliseconds(500)))
        let session = try await provider.startSession(fake.config)
        var reader = EventReader(session)
        let child = try await waitForChild(fake)
        await session.close()
        #expect(await reader.next(where: \.isTerminated) == .terminated(AgentTermination(reason: .closed)))
        try await expectEnded(child)
        // 閉じた後の操作
        await session.close()
        await #expect(throws: ClaudeCodeSessionError.closed) {
            try await session.setMode("plan")
        }
    }

    @Test func missingExecutableIsReported() async throws {
        let provider = ClaudeCodeProvider(configuration: .init(locate: { nil }))
        await #expect(throws: ClaudeCodeSessionError.executableNotFound) {
            _ = try await provider.startSession(AgentSessionConfig(workingDirectory: URL(filePath: "/tmp")))
        }
        let detection = await provider.detect()
        #expect(detection.executable == nil)
        #expect(!detection.isUsable)
    }

    // MARK: 補助

    private func waitForChild(_ fake: FakeAgent) async throws -> Int32 {
        for _ in 0..<100 {
            if let pid = fake.childPID { return pid }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("The child process was not started")
        throw CancellationError()
    }

    /// プロセスが（2 秒のうちに）いなくなったこと
    private func expectEnded(_ pid: Int32) async throws {
        for _ in 0..<40 {
            if kill(pid, 0) != 0 { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Process \(pid) is still running")
        kill(pid, SIGKILL)
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
