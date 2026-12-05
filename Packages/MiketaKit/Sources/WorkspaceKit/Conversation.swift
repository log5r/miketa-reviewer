import AgentKit
import Foundation

/// 会話の項目（設計 6.5）。対話パネル（T64）が 1 行ずつ出す
public struct ConversationItem: Sendable, Hashable, Identifiable {
    /// 組み立てた順の番号
    public var id: Int
    public var content: Content

    public init(id: Int, content: Content) {
        self.id = id
        self.content = content
    }

    public enum Content: Sendable, Hashable {
        /// 利用者が送った本文
        case userMessage(TurnID, [PromptContent])
        /// エージェントの応答の本文（Markdown）。`messageID` は断片をつなぐのに使う
        case agentMessage(text: String, messageID: String?)
        /// 思考
        case thought(text: String, messageID: String?)
        /// ツール呼び出し。更新を当てた後の形
        case toolCall(ToolCall)
        /// 計画と TODO。届くたびに新しい項目にする
        case plan(AgentPlan)
        /// 権限要求と、その状態
        case permissionRequest(PermissionRequest, PermissionRequestState)
        /// ターンの要約（AG-13）
        case turnSummary(TurnSummaryRecord)
        /// 知らせ（エラーで終わったターン、予期しない終了）
        case notice(ConversationNotice)
    }
}

/// 権限要求の状態
public enum PermissionRequestState: Sendable, Hashable {
    /// 応答を待っている
    case pending
    /// アプリが応えた
    case decided(PermissionDecision)
    /// 相手の側で片付いた（取り消された、ほかの経路で決まった）
    case resolved
}

/// 会話の中の知らせ
public enum ConversationNotice: Sendable, Hashable {
    /// ターンがエラーで終わった。`message` は分かるとき
    case turnFailed(TurnID, message: String?)
    /// CLI が予期せず終わった
    case sessionTerminated(AgentTermination)
}

/// 項目の変化。表示は変わった項目だけを作り直す（T64）
public enum ConversationChange: Sendable, Hashable {
    case none
    case appended(Int)
    case updated(Int)
}

/// 記録の中身から会話の項目を組み立てる（設計 6.5）。純粋で、記録の読み込みと、受け取るたびの更新に同じものを使う
public struct ConversationBuilder: Sendable {
    public private(set) var items: [ConversationItem] = []
    /// ツール呼び出しの ID → 項目の添字
    private var toolCallIndex: [ToolCallID: Int] = [:]
    /// 権限要求の ID → 項目の添字
    private var permissionIndex: [PermissionRequestID: Int] = [:]

    public init() {}

    /// 記録の中身を順に当てる
    public init(_ entries: some Sequence<TranscriptEntry>) {
        for entry in entries {
            apply(entry)
        }
    }

    @discardableResult
    public mutating func apply(_ entry: TranscriptEntry) -> ConversationChange {
        switch entry {
        case .turnStarted(let turn, let prompt):
            return append(.userMessage(turn, prompt))
        case .messageChunk(let chunk):
            if let last = items.indices.last, case .agentMessage(let text, let id) = items[last].content, id == chunk.messageID {
                items[last].content = .agentMessage(text: text + chunk.text, messageID: id)
                return .updated(last)
            }
            return append(.agentMessage(text: chunk.text, messageID: chunk.messageID))
        case .thoughtChunk(let chunk):
            if let last = items.indices.last, case .thought(let text, let id) = items[last].content, id == chunk.messageID {
                items[last].content = .thought(text: text + chunk.text, messageID: id)
                return .updated(last)
            }
            return append(.thought(text: chunk.text, messageID: chunk.messageID))
        case .toolCall(let call):
            if let index = toolCallIndex[call.id] {
                items[index].content = .toolCall(call)
                return .updated(index)
            }
            let change = append(.toolCall(call))
            toolCallIndex[call.id] = items.count - 1
            return change
        case .toolCallUpdate(let update):
            guard let index = toolCallIndex[update.id], case .toolCall(var call) = items[index].content else { return .none }
            if let status = update.status { call.status = status }
            if let title = update.title { call.title = title }
            if let locations = update.locations { call.locations = locations }
            if let content = update.content { call.content = content }
            items[index].content = .toolCall(call)
            return .updated(index)
        case .plan(let plan):
            return append(.plan(plan))
        case .permissionRequest(let request):
            let change = append(.permissionRequest(request, .pending))
            permissionIndex[request.id] = items.count - 1
            return change
        case .permissionDecision(let id, let decision):
            return setPermissionState(id, .decided(decision))
        case .permissionRequestResolved(let id):
            // 応えた後に届く取り消しは、応答の記録を残す
            guard let index = permissionIndex[id], case .permissionRequest(_, .pending) = items[index].content else { return .none }
            return setPermissionState(id, .resolved)
        case .turnEnded(let turn, let reason):
            guard case .error(let message) = reason else { return .none }
            return append(.notice(.turnFailed(turn, message: message)))
        case .turnSummary(let summary):
            return append(.turnSummary(summary))
        case .terminated(let termination):
            // CLI は終わるときに待っている権限要求を捨てる。もう応えられないので片付いたものにする
            let resolved = resolvePendingPermissions()
            guard termination.isUnexpected else { return resolved.first.map(ConversationChange.updated) ?? .none }
            return append(.notice(.sessionTerminated(termination)))
        case .unknown, .other:
            return .none
        }
    }

    /// 応答を待っている権限要求をすべて片付いたものにする（CLI が終わった、動いていないセッションを戻した）。
    /// 変えた項目の添字を返す
    @discardableResult
    public mutating func resolvePendingPermissions() -> [Int] {
        var changed: [Int] = []
        for index in items.indices {
            guard case .permissionRequest(let request, .pending) = items[index].content else { continue }
            items[index].content = .permissionRequest(request, .resolved)
            changed.append(index)
        }
        return changed
    }

    private mutating func append(_ content: ConversationItem.Content) -> ConversationChange {
        items.append(ConversationItem(id: items.count, content: content))
        return .appended(items.count - 1)
    }

    private mutating func setPermissionState(_ id: PermissionRequestID, _ state: PermissionRequestState) -> ConversationChange {
        guard let index = permissionIndex[id], case .permissionRequest(let request, _) = items[index].content else { return .none }
        items[index].content = .permissionRequest(request, state)
        return .updated(index)
    }
}
