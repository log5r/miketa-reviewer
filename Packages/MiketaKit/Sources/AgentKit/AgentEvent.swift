import Foundation

/// セッションから届く出来事（設計書 6.2）。区分は ACP の `session/update` に合わせる。
///
/// 受け取ったメッセージのバイト列（`raw`）を持ち、プロバイダ固有の情報を失わない。1 つのメッセージから
/// 複数の出来事ができるとき（Claude Code の assistant メッセージに本文とツール呼び出しがあるなど）は、
/// 最初の出来事だけが `raw` を持ち、残りは nil にする（会話の記録で同じ行を重ねないため。設計書 6.5）。
public struct AgentEvent: Sendable, Hashable {
    public var kind: Kind
    public var raw: RawMessage?

    public init(_ kind: Kind, raw: RawMessage? = nil) {
        self.kind = kind
        self.raw = raw
    }

    public enum Kind: Sendable, Hashable {
        /// ターンが始まった（送信が受理された）
        case turnStarted(TurnID)
        /// 応答の本文の断片（agent_message_chunk）
        case messageChunk(ContentChunk)
        /// 思考の断片（agent_thought_chunk）
        case thoughtChunk(ContentChunk)
        /// ツール呼び出しの開始（tool_call）
        case toolCall(ToolCall)
        /// ツール呼び出しの更新（tool_call_update）
        case toolCallUpdate(ToolCallUpdate)
        /// 計画と TODO（plan）
        case plan(AgentPlan)
        /// 権限要求（session/request_permission に当たる）
        case permissionRequest(PermissionRequest)
        /// 権限要求が相手の側で片付いた（取り消された、ほかの経路で決まった）
        case permissionRequestResolved(PermissionRequestID)
        /// 使用量（AG-21）
        case usage(UsageUpdate)
        /// 能力が変わった（モードやモデルが切り替わった、候補が届いたなど。AG-28）
        case capabilitiesChanged(AgentCapabilities)
        /// ターンの終わり
        case turnEnded(TurnID, StopReason)
        /// 未知の種類。捨てずに記録して続ける（AG-28）
        case unknown
        /// セッションが終わった（CLI の終了、閉じた）。この後は出来事が届かない
        case terminated(AgentTermination)
    }
}

/// 本文や思考の断片
public struct ContentChunk: Sendable, Hashable, Codable {
    /// 断片の文字列（Markdown）
    public var text: String
    /// 断片が属するメッセージの ID（分かるとき）。同じ ID の断片を連結する
    public var messageID: String?

    public init(text: String, messageID: String? = nil) {
        self.text = text
        self.messageID = messageID
    }
}

// MARK: - ツール呼び出し

/// ツールの種類（ACP の ToolKind）。表示の要約に使う
public enum ToolKind: String, Sendable, Hashable, Codable, CaseIterable {
    case read, edit, delete, move, search, execute, think, fetch, switchMode = "switch_mode", other
}

/// ツール呼び出しの状態（ACP の ToolCallStatus）
public enum ToolCallStatus: String, Sendable, Hashable, Codable {
    case pending, inProgress = "in_progress", completed, failed
}

/// ツール呼び出しが触れる場所（ACP の ToolCallLocation）。AG-12 のファイルの参照に使う
public struct ToolCallLocation: Sendable, Hashable, Codable {
    /// パス。絶対パスか、セッションの作業ディレクトリからの相対パス
    public var path: String
    /// 1 始まりの行番号（分かるとき）
    public var line: Int?

    public init(path: String, line: Int? = nil) {
        self.path = path
        self.line = line
    }
}

/// ファイルの編集の提案（AG-07）。Claude Code では権限要求の入力から作る。ファイルを読まないので、
/// ファイル全体の差分にするのは使う側（T68）が行う
public enum FileEdit: Sendable, Hashable, Codable {
    /// ファイルの全文を書く（Write）
    case write(path: String, content: String)
    /// 文字列を置き換える（Edit）。`replaceAll` が偽なら最初の 1 か所（一意であることが前提）
    case replace(path: String, oldString: String, newString: String, replaceAll: Bool)

    public var path: String {
        switch self {
        case .write(let path, _), .replace(let path, _, _, _): path
        }
    }
}

/// ツール呼び出しの内容（ACP の ToolCallContent）
public enum ToolCallContent: Sendable, Hashable, Codable {
    /// 文字列（ツールの出力など）
    case text(String)
    /// ファイルの編集
    case edit(FileEdit)
}

/// ツール呼び出し（ACP の tool_call）
public struct ToolCall: Sendable, Hashable, Codable {
    public var id: ToolCallID
    /// プロバイダでのツールの名前（Read、Edit、Bash など）
    public var name: String
    public var kind: ToolKind
    /// 表示用の題（`src/a.swift を読む` の元になる短い文字列。コマンドの本文、パスなど）
    public var title: String
    public var status: ToolCallStatus
    public var locations: [ToolCallLocation]
    public var content: [ToolCallContent]
    /// ツールへの入力（型を決めない）
    public var rawInput: JSONValue?

    public init(
        id: ToolCallID,
        name: String,
        kind: ToolKind,
        title: String,
        status: ToolCallStatus = .pending,
        locations: [ToolCallLocation] = [],
        content: [ToolCallContent] = [],
        rawInput: JSONValue? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.title = title
        self.status = status
        self.locations = locations
        self.content = content
        self.rawInput = rawInput
    }
}

/// ツール呼び出しの更新（ACP の tool_call_update）。nil の項目は変えない
public struct ToolCallUpdate: Sendable, Hashable, Codable {
    public var id: ToolCallID
    public var status: ToolCallStatus?
    public var title: String?
    public var locations: [ToolCallLocation]?
    public var content: [ToolCallContent]?
    /// ツールの出力（型を決めない）
    public var rawOutput: JSONValue?

    public init(
        id: ToolCallID,
        status: ToolCallStatus? = nil,
        title: String? = nil,
        locations: [ToolCallLocation]? = nil,
        content: [ToolCallContent]? = nil,
        rawOutput: JSONValue? = nil
    ) {
        self.id = id
        self.status = status
        self.title = title
        self.locations = locations
        self.content = content
        self.rawOutput = rawOutput
    }
}

// MARK: - 計画

/// 計画と TODO（ACP の plan）。届くたびに全体を置き換える
public struct AgentPlan: Sendable, Hashable, Codable {
    public var entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    public struct Entry: Sendable, Hashable, Codable {
        public var content: String
        public var status: Status

        public init(content: String, status: Status) {
            self.content = content
            self.status = status
        }
    }

    public enum Status: String, Sendable, Hashable, Codable {
        case pending, inProgress = "in_progress", completed
    }
}

// MARK: - 権限要求

/// 権限要求（ACP の session/request_permission）
public struct PermissionRequest: Sendable, Hashable, Codable {
    public var id: PermissionRequestID
    /// 要求の対象のツール呼び出し。編集の提案は `content` の `.edit` に入る
    public var toolCall: ToolCall
    /// 出せる選択肢。プロバイダが選べるものだけを入れる
    public var options: [PermissionOption]

    public init(id: PermissionRequestID, toolCall: ToolCall, options: [PermissionOption]) {
        self.id = id
        self.toolCall = toolCall
        self.options = options
    }

    /// 編集の提案（あれば）
    public var proposedEdit: FileEdit? {
        for case .edit(let edit) in toolCall.content { return edit }
        return nil
    }
}

/// 権限要求の選択肢の種類（ACP の PermissionOptionKind）
public enum PermissionOption: String, Sendable, Hashable, Codable, CaseIterable {
    case allowOnce = "allow_once"
    case allowAlways = "allow_always"
    case rejectOnce = "reject_once"
    case rejectAlways = "reject_always"
}

/// 権限要求への応答（設計書 6.1）。「常に」の範囲はセッションの間（仕様 AG-06。CLI の設定ファイルには書かない）
public enum PermissionDecision: Sendable, Hashable, Codable {
    /// 許可する。`revisedEdit` は利用者が直した編集の提案（AG-07。M10）
    case allow(always: Bool, revisedEdit: FileEdit?)
    /// 拒否する。`reason` はエージェントに伝える理由（AG-06）
    case reject(always: Bool, reason: String?)

    public static let allowOnce = PermissionDecision.allow(always: false, revisedEdit: nil)
    public static let rejectOnce = PermissionDecision.reject(always: false, reason: nil)
}

// MARK: - 使用量、ターンの終わり、終了

/// 使用量（AG-21）。分からない項目は nil
public struct UsageUpdate: Sendable, Hashable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadTokens: Int?
    public var costUSD: Double?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, cacheReadTokens: Int? = nil, costUSD: Double? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.costUSD = costUSD
    }
}

/// ターンの終わり方（ACP の StopReason に、エラーを足したもの）
public enum StopReason: Sendable, Hashable, Codable {
    case endTurn
    case maxTokens
    case maxTurnRequests
    case refusal
    case cancelled
    /// エージェントの側の失敗。`message` は利用者に見せる説明（分かるとき）
    case error(message: String?)
}

/// セッションの終わり（設計書 6.2）
public struct AgentTermination: Sendable, Hashable, Codable {
    public var reason: Reason
    /// 標準エラーの末尾など、異常終了の手がかり。利用者に見せる
    public var diagnostics: String?

    public init(reason: Reason, diagnostics: String? = nil) {
        self.reason = reason
        self.diagnostics = diagnostics
    }

    public enum Reason: Sendable, Hashable, Codable {
        /// アプリが閉じた（`AgentSession.close()`）
        case closed
        /// CLI が終了コードで終わった
        case exited(Int32)
        /// CLI がシグナルで終わった
        case signaled(Int32)
        /// 送受信が失敗した
        case connectionFailed
    }

    /// アプリが閉じたのでなく、予期せず終わったか
    public var isUnexpected: Bool {
        if case .closed = reason { false } else { true }
    }
}
