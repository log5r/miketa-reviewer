import Foundation

/// 文字列を包んだ識別子の共通の形
public protocol AgentStringIdentifier: RawRepresentable, Sendable, Hashable, Codable,
    CustomStringConvertible, ExpressibleByStringLiteral where RawValue == String
{
    init(rawValue: String)
}

extension AgentStringIdentifier {
    public init(_ rawValue: String) { self.init(rawValue: rawValue) }
    public init(stringLiteral value: String) { self.init(rawValue: value) }
    public var description: String { rawValue }
}

/// プロバイダの種類（設計書 6.1）
public struct AgentProviderID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let claudeCode = AgentProviderID(rawValue: "claude-code")
    public static let codex = AgentProviderID(rawValue: "codex")
}

/// セッションの ID。プロバイダが決める（Claude Code の session_id、Codex の thread id）
public struct AgentSessionID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// ターンの ID。セッションの中で一意。アプリが送信のときに振る
public struct TurnID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// 権限要求の ID。応答に使う
public struct PermissionRequestID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// ツール呼び出しの ID
public struct ToolCallID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// 権限モードの ID（Claude Code の `default`、`acceptEdits`、`plan`、`auto`、`bypassPermissions` など）
public struct AgentModeID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// モデルの ID
public struct AgentModelID: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// 推論の強さ（AG-09）。値の候補はプロバイダが `AgentCapabilities` で示す
public struct ReasoningEffort: AgentStringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// 送受信するメッセージの ID（設計書 6.3）。JSON-RPC は数か文字列、Claude Code の制御プロトコルは文字列
public enum MessageID: Sendable, Hashable, CustomStringConvertible {
    case integer(Int64)
    case string(String)

    /// JSON の値から作る。数でも文字列でもなければ nil
    public init?(_ value: JSONValue) {
        if let integer = value.integerValue {
            self = .integer(integer)
        } else if let string = value.stringValue {
            self = .string(string)
        } else {
            return nil
        }
    }

    public var json: JSONValue {
        switch self {
        case .integer(let value): .integer(value)
        case .string(let value): .string(value)
        }
    }

    public var description: String {
        switch self {
        case .integer(let value): String(value)
        case .string(let value): value
        }
    }
}
