import AgentClaudeCode
import AgentKit
import Foundation
import Testing

/// 送るもの（設計書 6.6。T58）。記録した「送った行」と、コーデックが作るバイト列が一致すること
struct ClaudeCodeEncodingTests {
    /// 記録の送った行を、コーデックで作り直す。作り直せない種類なら nil
    static func reencode(_ line: ClaudeCodeFixture.Line, in fixture: ClaudeCodeFixture) throws -> Data? {
        let value = try #require(line.json)
        switch value["type"]?.stringValue {
        case "user":
            let content = try #require(value["message"]?["content"])
            if let text = content.stringValue {
                return ClaudeCodeCodec.userMessage([.text(text)])
            }
            // 参照の記録（本文と @a.txt#L2-2）
            let texts = try #require(content.arrayValue).compactMap { $0["text"]?.stringValue }
            let prompt: [PromptContent] = texts.map { text in
                text == "@a.txt#L2-2" ? .reference(FileReference(path: "a.txt", lines: 2...2)) : .text(text)
            }
            return ClaudeCodeCodec.userMessage(prompt)
        case "control_request":
            let id = try #require(value["request_id"]?.stringValue)
            let request = try #require(value["request"])
            switch request["subtype"]?.stringValue {
            case "initialize": return ClaudeCodeCodec.initializeRequest(id: id)
            case "interrupt": return ClaudeCodeCodec.interruptRequest(id: id)
            case "set_permission_mode":
                return ClaudeCodeCodec.setPermissionModeRequest(id: id, mode: AgentModeID(try #require(request["mode"]?.stringValue)))
            case "set_model":
                return ClaudeCodeCodec.setModelRequest(id: id, model: AgentModelID(try #require(request["model"]?.stringValue)))
            default: return nil
            }
        case "control_response":
            // 権限要求への応答。対応する要求を記録から探す
            let response = try #require(value["response"])
            let requestID = try #require(response["request_id"].flatMap(MessageID.init))
            let permission = try #require(fixture.outputs.lazy.compactMap { line -> ClaudeCodePermissionRequest? in
                guard let json = line.json, json["request_id"].flatMap(MessageID.init) == requestID,
                      case .permission(let request) = ClaudeCodeCodec.decodeControlRequest(json) else { return nil }
                return request
            }.first)
            let body = try #require(response["response"])
            let decision: PermissionDecision = body["behavior"]?.stringValue == "allow"
                ? .allowOnce
                : .reject(always: false, reason: body["message"]?.stringValue)
            return ClaudeCodeCodec.permissionResponse(requestID: requestID, decision: decision, for: permission)
        default:
            return nil
        }
    }

    @Test(arguments: ClaudeCodeFixture.names)
    func sentBytesMatchTheRecording(name: String) throws {
        let fixture = try ClaudeCodeFixture(name)
        #expect(!fixture.inputs.isEmpty)
        for line in fixture.inputs {
            let encoded = try #require(try Self.reencode(line, in: fixture), "Unknown input: \(line.text)")
            #expect(String(decoding: encoded, as: UTF8.self) == line.text)
            #expect(!encoded.contains(0x0A))
        }
    }

    @Test func launchArgumentsMatchTheRecordings() throws {
        #expect(ClaudeCodeCodec.arguments(ClaudeCodeLaunchOptions(model: "haiku")) == (try ClaudeCodeFixture("text")).arguments)
        #expect(
            ClaudeCodeCodec.arguments(ClaudeCodeLaunchOptions(model: "haiku", effort: "high", showsThinking: true))
                == (try ClaudeCodeFixture("thinking")).arguments
        )
        let resumed = ClaudeCodeCodec.arguments(ClaudeCodeLaunchOptions(mode: "plan", resume: "abc"))
        #expect(Array(resumed.suffix(4)) == ["--permission-mode", "plan", "--resume", "abc"])
        // CLAUDE.md や設定の読み込みを制限しない（AG-15）
        #expect(!resumed.contains("--setting-sources"))
        #expect(!ClaudeCodeCodec.arguments(ClaudeCodeLaunchOptions()).contains("--thinking-display"))
    }

    // MARK: 権限要求への応答

    static func editPermission() throws -> ClaudeCodePermissionRequest {
        let fixture = try ClaudeCodeFixture("edit-write")
        return try #require(fixture.outputs.lazy.compactMap { line -> ClaudeCodePermissionRequest? in
            guard let json = line.json, case .permission(let request) = ClaudeCodeCodec.decodeControlRequest(json) else { return nil }
            return request
        }.first)
    }

    @Test func allowAlwaysReturnsSuggestionsScopedToTheSession() throws {
        var permission = try Self.editPermission()
        permission.suggestions = [[
            "type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "mkdir -p out"]],
            "behavior": "allow", "destination": "localSettings",
        ]]
        let data = ClaudeCodeCodec.permissionResponse(
            requestID: .string("r1"),
            decision: .allow(always: true, revisedEdit: nil),
            for: permission
        )
        let response = try #require(JSONValue(parsing: data)?["response"]?["response"])
        // CLI の設定ファイル（localSettings）でなくセッションの間だけ（M9）
        #expect(response["updatedPermissions"] == [[
            "type": "addRules", "rules": [["toolName": "Bash", "ruleContent": "mkdir -p out"]],
            "behavior": "allow", "destination": "session",
        ]])
        #expect(response["updatedInput"] == permission.input)
    }

    @Test func revisedEditsReplaceTheInput() throws {
        let edit = try Self.editPermission()
        let data = ClaudeCodeCodec.permissionResponse(
            requestID: .string("r1"),
            decision: .allow(always: false, revisedEdit: .replace(
                path: "/Users/user/project/a.txt", oldString: "apple", newString: "cherry", replaceAll: false
            )),
            for: edit
        )
        let input = try #require(JSONValue(parsing: data)?["response"]?["response"]?["updatedInput"])
        #expect(input["new_string"] == "cherry")
        #expect(input["old_string"] == "apple")
        #expect(input["updatedPermissions"] == nil)

        var write = edit
        write.input = ["file_path": "/Users/user/project/b.txt", "content": "new file\n"]
        let written = ClaudeCodeCodec.permissionResponse(
            requestID: .string("r2"),
            decision: .allow(always: false, revisedEdit: .write(path: "/Users/user/project/b.txt", content: "直した\n")),
            for: write
        )
        #expect(JSONValue(parsing: written)?["response"]?["response"]?["updatedInput"]?["content"] == "直した\n")
    }

    @Test func rejectionWithoutAReasonSendsADefaultMessage() throws {
        let edit = try Self.editPermission()
        for reason in [nil, "  "] as [String?] {
            let data = ClaudeCodeCodec.permissionResponse(requestID: .string("r"), decision: .reject(always: false, reason: reason), for: edit)
            let response = JSONValue(parsing: data)?["response"]?["response"]
            #expect(response?["behavior"] == "deny")
            #expect(response?["message"]?.stringValue?.isEmpty == false)
        }
    }

    @Test func otherRequestsAreEncoded() throws {
        #expect(String(decoding: ClaudeCodeCodec.setEffortRequest(id: "r9", effort: "low"), as: UTF8.self)
            == #"{"request":{"settings":{"effortLevel":"low"},"subtype":"apply_flag_settings"},"request_id":"r9","type":"control_request"}"#)
        #expect(String(decoding: ClaudeCodeCodec.errorResponse(requestID: .string("x"), message: "Unsupported"), as: UTF8.self)
            == #"{"response":{"error":"Unsupported","request_id":"x","subtype":"error"},"type":"control_response"}"#)
    }

    @Test func referencesBecomeMentions() throws {
        let data = ClaudeCodeCodec.userMessage([
            .text("見て"),
            .reference(FileReference(path: "src/a.swift")),
            .reference(FileReference(path: "src", isDirectory: true)),
            .reference(FileReference(path: "My Folder/b c.txt", lines: 3...7)),
        ])
        let content = try #require(JSONValue(parsing: data)?["message"]?["content"]?.arrayValue)
        #expect(content.compactMap { $0["text"]?.stringValue } == ["見て", "@src/a.swift", "@src/", ##"@"My Folder/b c.txt"#L3-7"##])
    }
}
