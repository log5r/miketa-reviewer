import AgentKit
import Foundation

/// Claude Code の JSON ストリームと制御プロトコルの経路（設計書 6.3、6.6）。
///
/// `control_request`（どちらの向きでも `request_id`）は要求、`control_response`（`response.request_id`）は応答、
/// それ以外の種類（`assistant`、`stream_event`、`result` など）は通知として扱う。
public struct ClaudeCodeRouting: MessageRouting {
    public init() {}

    public func classify(_ message: JSONValue) -> MessageClassification? {
        guard let type = message["type"]?.stringValue else { return nil }
        switch type {
        case "control_request":
            return message["request_id"].flatMap(MessageID.init).map(MessageClassification.request)
        case "control_response":
            return message["response"]?["request_id"].flatMap(MessageID.init).map(MessageClassification.response)
        default:
            return .notification
        }
    }
}

/// 起動の指定（設計書 6.6）
public struct ClaudeCodeLaunchOptions: Sendable, Hashable {
    public var mode: AgentModeID?
    public var model: AgentModelID?
    public var effort: ReasoningEffort?
    /// 再開するセッション
    public var resume: AgentSessionID?
    /// 新しいセッションの ID（UUID）。アプリが振り、`--session-id` で渡す。再開のときは使わない
    public var sessionID: AgentSessionID?
    /// 思考の本文を受け取る（非公開のフラグ。仕様 10.1）
    public var showsThinking: Bool

    public init(
        mode: AgentModeID? = nil,
        model: AgentModelID? = nil,
        effort: ReasoningEffort? = nil,
        resume: AgentSessionID? = nil,
        sessionID: AgentSessionID? = nil,
        showsThinking: Bool = false
    ) {
        self.mode = mode
        self.model = model
        self.effort = effort
        self.resume = resume
        self.sessionID = sessionID
        self.showsThinking = showsThinking
    }
}

/// CLI から届いた通知を読んだもの（設計書 6.6）。ターンの ID はセッションが振るので、ここでは持たない
public enum ClaudeCodeMessage: Sendable, Hashable {
    /// ターンに依らない出来事（本文と思考の断片、ツール呼び出しとその更新、計画、使用量）
    case event(AgentEvent.Kind)
    /// `system` / `init`。ターンごとに届く
    case sessionInitialized(ClaudeCodeSystemInit)
    /// `result`。ターンの終わり
    case turnResult(ClaudeCodeTurnResult)
    /// 知っている種類だが、出来事にしないもの（フック、状態、利用制限、ストリームの区切り、送り済みの本文の全体など）
    case ignored
    /// 知らない種類
    case unknown
}

/// `system` / `init` の内容
public struct ClaudeCodeSystemInit: Sendable, Hashable {
    public var sessionID: AgentSessionID
    /// 解決したモデルの名前（`claude-haiku-5-5` など）
    public var model: String?
    public var permissionMode: AgentModeID?
    public var slashCommands: [String]
    public var cliVersion: AgentVersion?
}

/// `result` の内容
public struct ClaudeCodeTurnResult: Sendable, Hashable {
    public var sessionID: AgentSessionID?
    public var stopReason: StopReason
    public var usage: UsageUpdate?
}

/// CLI から届いた制御要求を読んだもの
public enum ClaudeCodeControlRequest: Sendable, Hashable {
    /// `can_use_tool`。ツールを使う前の権限要求
    case permission(ClaudeCodePermissionRequest)
    /// アプリが扱わない種類（フックの呼び出し、MCP など）。エラーで応える
    case unsupported(subtype: String?)
}

/// `can_use_tool` の内容。応答を作るのに入力と提案を使う
public struct ClaudeCodePermissionRequest: Sendable, Hashable {
    public var request: PermissionRequest
    public var toolName: String
    public var input: JSONValue
    /// CLI が示す「常に許可」の規則（`permission_suggestions`）
    public var suggestions: [JSONValue]
}

/// 制御要求への応答の失敗
public struct ClaudeCodeControlError: Error, Sendable, Hashable {
    /// CLI のエラーの文（利用者に見せる。英語）
    public var message: String
    public var code: String?

    public init(message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }
}

/// Claude Code の JSON ストリームの入出力と制御プロトコルを、`AgentKit` の型と相互に変換する純粋関数（設計書 6.6）。
/// ファイルを読まず、状態を持たない
public enum ClaudeCodeCodec {
    /// 思考の本文を表示する非公開のフラグ `--thinking-display` が使える最低版（仕様 10.1 で確かめた版）
    public static let thinkingDisplayMinimumVersion = AgentVersion([2, 1, 325])

    /// 権限モード（仕様 10.1）。`auto` と `bypassPermissions` は、選ぶときに警告を伴う操作を求める（AG-08。M9）
    public static let permissionModes: [AgentMode] = [
        AgentMode(id: "default"),
        AgentMode(id: "acceptEdits"),
        AgentMode(id: "plan"),
        AgentMode(id: "auto", skipsPermissionPrompts: true),
        AgentMode(id: "dontAsk"),
        AgentMode(id: "bypassPermissions", skipsPermissionPrompts: true),
    ]

    /// 拒否の理由がないときに CLI へ返す文
    static let defaultDenialMessage = "The user denied this action."

    // MARK: - 起動引数

    /// 起動引数（仕様 10.1）。CLAUDE.md や設定の読み込みを制限する引数（`--setting-sources` など）は付けない（AG-15）
    public static func arguments(_ options: ClaudeCodeLaunchOptions) -> [String] {
        var arguments = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--permission-prompt-tool", "stdio",
        ]
        if let model = options.model {
            arguments += ["--model", model.rawValue]
        }
        if let mode = options.mode {
            arguments += ["--permission-mode", mode.rawValue]
        }
        if options.showsThinking {
            arguments += ["--thinking-display", "summarized"]
        }
        if let effort = options.effort {
            arguments += ["--effort", effort.rawValue]
        }
        if let resume = options.resume {
            arguments += ["--resume", resume.rawValue]
        } else if let sessionID = options.sessionID {
            arguments += ["--session-id", sessionID.rawValue]
        }
        return arguments
    }

    // MARK: - 送る

    /// 利用者の発言。本文 1 つだけなら文字列、そうでなければ本文のブロックの並びにする。
    /// 参照は CLI が展開する `@path` の形にする（行範囲は `#L開始-終了`。仕様 10.1）
    public static func userMessage(_ content: [PromptContent]) -> Data {
        let body: JSONValue
        if content.count == 1, case .text(let text) = content[0] {
            body = .string(text)
        } else {
            body = .array(content.map { item in
                ["type": "text", "text": .string(text(for: item))]
            })
        }
        let message: JSONValue = [
            "type": "user",
            "message": ["role": "user", "content": body],
            "parent_tool_use_id": nil,
            "session_id": "",
        ]
        return message.serialized()
    }

    /// 参照を `@path` の文字列にする。空白を含むパスは引用符で囲む
    static func text(for content: PromptContent) -> String {
        switch content {
        case .text(let text):
            return text
        case .reference(let reference):
            var path = reference.path
            if reference.isDirectory, !path.hasSuffix("/") {
                path += "/"
            }
            var mention = path.contains(where: \.isWhitespace) ? "@\"\(path)\"" : "@\(path)"
            if let lines = reference.lines {
                mention += "#L\(lines.lowerBound)-\(lines.upperBound)"
            }
            return mention
        }
    }

    /// 初期化の要求。応答にコマンドとモデルの一覧が入る
    public static func initializeRequest(id: String) -> Data {
        controlRequest(id: id, ["subtype": "initialize", "hooks": nil])
    }

    /// 中断の要求（AG-03）
    public static func interruptRequest(id: String) -> Data {
        controlRequest(id: id, ["subtype": "interrupt"])
    }

    /// 権限モードの切り替え（AG-08）
    public static func setPermissionModeRequest(id: String, mode: AgentModeID) -> Data {
        controlRequest(id: id, ["subtype": "set_permission_mode", "mode": .string(mode.rawValue)])
    }

    /// モデルの切り替え（AG-09）
    public static func setModelRequest(id: String, model: AgentModelID) -> Data {
        controlRequest(id: id, ["subtype": "set_model", "model": .string(model.rawValue)])
    }

    /// 推論の強さの切り替え（AG-09）。公開の要求がないので、フラグの設定（`apply_flag_settings`）の
    /// `effortLevel` を変える（計画 3 の D10）
    public static func setEffortRequest(id: String, effort: ReasoningEffort) -> Data {
        controlRequest(id: id, ["subtype": "apply_flag_settings", "settings": ["effortLevel": .string(effort.rawValue)]])
    }

    static func controlRequest(id: String, _ request: JSONValue) -> Data {
        let message: JSONValue = ["type": "control_request", "request_id": .string(id), "request": request]
        return message.serialized()
    }

    /// 権限要求への応答。
    ///
    /// - 許可は `updatedInput` に入力をそのまま返す。直した編集の提案（M10）があれば、Write は全文、Edit は
    ///   置換の後の文字列を差し替える。
    /// - 「常に許可」は、CLI が示した規則（`permission_suggestions`）の保存先をセッションに替えて返す（M9。
    ///   CLI の設定ファイルには書かない）。
    /// - 拒否は理由を `message` で返す（AG-06）。
    public static func permissionResponse(
        requestID: MessageID,
        decision: PermissionDecision,
        for request: ClaudeCodePermissionRequest
    ) -> Data {
        var response: [String: JSONValue]
        switch decision {
        case .allow(let always, let revisedEdit):
            response = ["behavior": "allow", "updatedInput": revisedInput(request.input, revisedEdit)]
            if always, !request.suggestions.isEmpty {
                response["updatedPermissions"] = .array(request.suggestions.map(sessionScoped))
            }
        case .reject(_, let reason):
            let message = reason.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            response = ["behavior": "deny", "message": .string(message ?? defaultDenialMessage)]
        }
        return controlResponse(requestID: requestID, .object(response))
    }

    /// アプリが扱わない制御要求への、エラーの応答
    public static func errorResponse(requestID: MessageID, message: String) -> Data {
        let value: JSONValue = [
            "type": "control_response",
            "response": ["subtype": "error", "request_id": requestID.json, "error": .string(message)],
        ]
        return value.serialized()
    }

    static func controlResponse(requestID: MessageID, _ response: JSONValue) -> Data {
        let value: JSONValue = [
            "type": "control_response",
            "response": ["subtype": "success", "request_id": requestID.json, "response": response],
        ]
        return value.serialized()
    }

    static func revisedInput(_ input: JSONValue, _ edit: FileEdit?) -> JSONValue {
        guard let edit, case .object(var object) = input else { return input }
        switch edit {
        case .write(_, let content):
            object["content"] = .string(content)
        case .replace(_, _, let newString, _):
            object["new_string"] = .string(newString)
        }
        return .object(object)
    }

    static func sessionScoped(_ suggestion: JSONValue) -> JSONValue {
        guard case .object(var object) = suggestion else { return suggestion }
        object["destination"] = "session"
        return .object(object)
    }

    // MARK: - 受ける

    /// 制御要求への応答を読む。成功なら `response` の中身（なければ空のオブジェクト）を返す
    public static func decodeControlResponse(_ raw: RawMessage) -> Result<JSONValue, ClaudeCodeControlError> {
        guard let response = raw.json?["response"] else {
            return .failure(ClaudeCodeControlError(message: "The response couldn’t be read.", code: nil))
        }
        if response["subtype"]?.stringValue == "success" {
            return .success(response["response"] ?? [:])
        }
        return .failure(ClaudeCodeControlError(
            message: response["error"]?.stringValue ?? "The request failed.",
            code: response["error_code"]?.stringValue
        ))
    }

    /// CLI からの制御要求を読む
    public static func decodeControlRequest(_ message: JSONValue) -> ClaudeCodeControlRequest {
        let request = message["request"]
        let subtype = request?["subtype"]?.stringValue
        guard subtype == "can_use_tool",
              let request,
              let requestID = message["request_id"].flatMap(MessageID.init),
              let toolName = request["tool_name"]?.stringValue
        else {
            return .unsupported(subtype: subtype)
        }
        let input = request["input"] ?? [:]
        let toolUseID = request["tool_use_id"]?.stringValue ?? requestID.description
        var toolCall = makeToolCall(id: ToolCallID(toolUseID), name: toolName, input: input)
        if let description = request["description"]?.stringValue, toolCall.title.isEmpty {
            toolCall.title = description
        }
        let suggestions = request["permission_suggestions"]?.arrayValue ?? []
        var options: [PermissionOption] = [.allowOnce]
        if !suggestions.isEmpty {
            options.append(.allowAlways)
        }
        options.append(.rejectOnce)
        return .permission(ClaudeCodePermissionRequest(
            request: PermissionRequest(id: PermissionRequestID(requestID.description), toolCall: toolCall, options: options),
            toolName: toolName,
            input: input,
            suggestions: suggestions
        ))
    }

    /// 通知を読む。1 つのメッセージから複数の出来事ができることがある
    public static func decodeNotification(_ message: JSONValue) -> [ClaudeCodeMessage] {
        switch message["type"]?.stringValue {
        case "stream_event":
            return [decodeStreamEvent(message)]
        case "assistant":
            return decodeAssistant(message)
        case "user":
            return decodeUser(message)
        case "result":
            return [.turnResult(decodeResult(message))]
        case "system":
            if message["subtype"]?.stringValue == "init", let sessionID = message["session_id"]?.stringValue {
                return [.sessionInitialized(ClaudeCodeSystemInit(
                    sessionID: AgentSessionID(sessionID),
                    model: message["model"]?.stringValue,
                    permissionMode: message["permissionMode"]?.stringValue.map(AgentModeID.init),
                    slashCommands: message["slash_commands"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                    cliVersion: message["claude_code_version"]?.stringValue.flatMap(AgentVersion.init(parsing:))
                ))]
            }
            return [.ignored]
        case "control_cancel_request":
            if let id = message["request_id"].flatMap(MessageID.init) {
                return [.event(.permissionRequestResolved(PermissionRequestID(id.description)))]
            }
            return [.unknown]
        case "rate_limit_event", "keep_alive":
            return [.ignored]
        default:
            return [.unknown]
        }
    }

    private static func decodeStreamEvent(_ message: JSONValue) -> ClaudeCodeMessage {
        guard let event = message["event"], let type = event["type"]?.stringValue else { return .unknown }
        switch type {
        case "content_block_delta":
            guard let delta = event["delta"] else { return .unknown }
            let messageID = message["api_message_id"]?.stringValue
            switch delta["type"]?.stringValue {
            case "text_delta":
                guard let text = delta["text"]?.stringValue, !text.isEmpty else { return .ignored }
                return .event(.messageChunk(ContentChunk(text: text, messageID: messageID)))
            case "thinking_delta":
                // フラグがないと本文は空で届く（仕様 10.1）
                guard let text = delta["thinking"]?.stringValue, !text.isEmpty else { return .ignored }
                return .event(.thoughtChunk(ContentChunk(text: text, messageID: messageID)))
            case "input_json_delta", "signature_delta", "citations_delta":
                return .ignored
            default:
                return .unknown
            }
        case "message_start", "message_delta", "message_stop", "content_block_start", "content_block_stop":
            return .ignored
        default:
            return .unknown
        }
    }

    /// assistant メッセージ。本文と思考は断片で送り済みなので、ツールの呼び出しだけを出来事にする
    private static func decodeAssistant(_ message: JSONValue) -> [ClaudeCodeMessage] {
        guard let content = message["message"]?["content"]?.arrayValue else { return [.unknown] }
        var results: [ClaudeCodeMessage] = []
        for block in content where block["type"]?.stringValue == "tool_use" {
            guard let id = block["id"]?.stringValue, let name = block["name"]?.stringValue else { continue }
            let input = block["input"] ?? [:]
            if name == "TodoWrite", let plan = plan(fromTodoWrite: input) {
                // TODO はツール呼び出しとして届く（仕様 10.1）。計画として出す
                results.append(.event(.plan(plan)))
            } else {
                results.append(.event(.toolCall(makeToolCall(id: ToolCallID(id), name: name, input: input))))
            }
        }
        return results.isEmpty ? [.ignored] : results
    }

    /// user メッセージ。ツールの結果をツール呼び出しの更新にする。利用者の発言の写し（中断の知らせなど）は出来事にしない
    private static func decodeUser(_ message: JSONValue) -> [ClaudeCodeMessage] {
        guard let content = message["message"]?["content"] else { return [.unknown] }
        guard let blocks = content.arrayValue else { return [.ignored] }
        var results: [ClaudeCodeMessage] = []
        for block in blocks where block["type"]?.stringValue == "tool_result" {
            guard let id = block["tool_use_id"]?.stringValue else { continue }
            let isError = block["is_error"]?.boolValue ?? false
            let text = toolResultText(block["content"])
            results.append(.event(.toolCallUpdate(ToolCallUpdate(
                id: ToolCallID(id),
                status: isError ? .failed : .completed,
                content: text.map { [.text($0)] },
                rawOutput: message["tool_use_result"]
            ))))
        }
        return results.isEmpty ? [.ignored] : results
    }

    private static func toolResultText(_ content: JSONValue?) -> String? {
        switch content {
        case .string(let text):
            return text
        case .array(let blocks):
            let texts = blocks.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        default:
            return nil
        }
    }

    private static func decodeResult(_ message: JSONValue) -> ClaudeCodeTurnResult {
        let subtype = message["subtype"]?.stringValue ?? ""
        let stopReason: StopReason
        switch subtype {
        case "success":
            switch message["stop_reason"]?.stringValue {
            case "max_tokens": stopReason = .maxTokens
            case "refusal": stopReason = .refusal
            default: stopReason = .endTurn
            }
        case "error_max_turns":
            stopReason = .maxTurnRequests
        default:
            let terminal = message["terminal_reason"]?.stringValue ?? ""
            if terminal.hasPrefix("aborted") {
                stopReason = .cancelled
            } else {
                let errors = message["errors"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let text = errors.isEmpty ? message["result"]?.stringValue : errors.joined(separator: "\n")
                stopReason = .error(message: text.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        let usage = message["usage"].map { usage in
            UsageUpdate(
                inputTokens: usage["input_tokens"]?.integerValue.map(Int.init),
                outputTokens: usage["output_tokens"]?.integerValue.map(Int.init),
                cacheReadTokens: usage["cache_read_input_tokens"]?.integerValue.map(Int.init),
                costUSD: message["total_cost_usd"]?.doubleValue
            )
        }
        return ClaudeCodeTurnResult(
            sessionID: message["session_id"]?.stringValue.map(AgentSessionID.init),
            stopReason: stopReason,
            usage: usage
        )
    }

    // MARK: - ツール

    /// ツールの名前と入力から、ツール呼び出しを作る（種類、題、場所、編集の提案）
    public static func makeToolCall(id: ToolCallID, name: String, input: JSONValue) -> ToolCall {
        let filePath = input["file_path"]?.stringValue ?? input["notebook_path"]?.stringValue
        let kind: ToolKind
        var title = name
        var locations: [ToolCallLocation] = []
        var content: [ToolCallContent] = []
        switch name {
        case "Read":
            kind = .read
            if let filePath {
                title = filePath
                let offset = input["offset"]?.integerValue.map(Int.init)
                locations = [ToolCallLocation(path: filePath, line: offset.map { max($0, 1) })]
            }
        case "Edit", "Write", "MultiEdit", "NotebookEdit":
            kind = .edit
            if let filePath {
                title = filePath
                locations = [ToolCallLocation(path: filePath)]
                if name == "Write", let text = input["content"]?.stringValue {
                    content = [.edit(.write(path: filePath, content: text))]
                } else if name == "Edit",
                          let oldString = input["old_string"]?.stringValue,
                          let newString = input["new_string"]?.stringValue {
                    content = [.edit(.replace(
                        path: filePath,
                        oldString: oldString,
                        newString: newString,
                        replaceAll: input["replace_all"]?.boolValue ?? false
                    ))]
                }
            }
        case "Bash":
            kind = .execute
            title = input["command"]?.stringValue ?? name
        case "Grep", "Glob":
            kind = .search
            title = input["pattern"]?.stringValue ?? name
            if let path = input["path"]?.stringValue {
                locations = [ToolCallLocation(path: path)]
            }
        case "WebFetch":
            kind = .fetch
            title = input["url"]?.stringValue ?? name
        case "WebSearch":
            kind = .fetch
            title = input["query"]?.stringValue ?? name
        case "Task", "Agent":
            kind = .think
            title = input["description"]?.stringValue ?? name
        case "EnterPlanMode", "ExitPlanMode":
            kind = .switchMode
        default:
            kind = .other
        }
        return ToolCall(
            id: id,
            name: name,
            kind: kind,
            title: title,
            status: .pending,
            locations: locations,
            content: content,
            rawInput: input
        )
    }

    /// TodoWrite の入力（`todos: [{content, status, activeForm}]`）を計画にする
    static func plan(fromTodoWrite input: JSONValue) -> AgentPlan? {
        guard let todos = input["todos"]?.arrayValue else { return nil }
        let entries = todos.compactMap { todo -> AgentPlan.Entry? in
            guard let content = todo["content"]?.stringValue else { return nil }
            let status = todo["status"]?.stringValue.flatMap(AgentPlan.Status.init(rawValue:)) ?? .pending
            return AgentPlan.Entry(content: content, status: status)
        }
        return AgentPlan(entries: entries)
    }

    // MARK: - 能力

    /// 初期化の応答と `system` / `init` から能力を作る（AG-28）
    public static func capabilities(
        initializeResponse: JSONValue?,
        systemInit: ClaudeCodeSystemInit?,
        options: ClaudeCodeLaunchOptions
    ) -> AgentCapabilities {
        let models = (initializeResponse?["models"]?.arrayValue ?? []).compactMap { model -> AgentModel? in
            guard let value = model["value"]?.stringValue, model["overflow"]?.boolValue != true else { return nil }
            return AgentModel(
                id: AgentModelID(value),
                name: model["displayName"]?.stringValue,
                description: model["description"]?.stringValue,
                efforts: model["supportedEffortLevels"]?.arrayValue?.compactMap(\.stringValue).map(ReasoningEffort.init) ?? []
            )
        }
        let commands = initializeResponse?["commands"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        let currentMode = systemInit?.permissionMode
            ?? initializeResponse?["current_permission_mode"]?.stringValue.map(AgentModeID.init)
            ?? options.mode
        return AgentCapabilities(
            modes: permissionModes,
            currentMode: currentMode,
            canSwitchMode: true,
            models: models,
            currentModel: options.model ?? (models.contains { $0.id == "default" } ? "default" : nil),
            canSwitchModel: true,
            currentEffort: options.effort,
            canChangeEffortDuringSession: true,
            showsThinking: options.showsThinking,
            slashCommands: commands ?? systemInit?.slashCommands ?? []
        )
    }
}
