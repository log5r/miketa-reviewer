import AgentKit
import Foundation
import Testing
import WorkspaceKit

/// 記録の中身から会話の項目を組み立てる（設計 6.5。T63）
struct ConversationBuilderTests {
    static let call = ToolCall(id: "tool-1", name: "Read", kind: .read, title: "a.swift", status: .pending)
    static let request = PermissionRequest(
        id: "request-1",
        toolCall: ToolCall(id: "tool-2", name: "Bash", kind: .execute, title: "ls"),
        options: [.allowOnce, .rejectOnce]
    )

    static func contents(_ builder: ConversationBuilder) -> [ConversationItem.Content] {
        builder.items.map(\.content)
    }

    @Test func userMessageComesFromTheStartOfATurn() {
        var builder = ConversationBuilder()
        let change = builder.apply(.turnStarted("turn-1", prompt: [.text("直して")]))
        #expect(change == .appended(0))
        #expect(Self.contents(builder) == [.userMessage("turn-1", [.text("直して")])])
        #expect(builder.items.map(\.id) == [0])
    }

    /// 同じメッセージの断片は連結し、違うメッセージと種類の違う断片は新しい項目にする
    @Test func chunksOfTheSameMessageAreJoined() {
        var builder = ConversationBuilder()
        #expect(builder.apply(.messageChunk(ContentChunk(text: "こん", messageID: "m1"))) == .appended(0))
        #expect(builder.apply(.messageChunk(ContentChunk(text: "にちは", messageID: "m1"))) == .updated(0))
        #expect(builder.apply(.thoughtChunk(ContentChunk(text: "考え", messageID: "m1"))) == .appended(1))
        #expect(builder.apply(.thoughtChunk(ContentChunk(text: "中", messageID: "m1"))) == .updated(1))
        #expect(builder.apply(.messageChunk(ContentChunk(text: "次", messageID: "m1"))) == .appended(2))
        #expect(builder.apply(.messageChunk(ContentChunk(text: "別", messageID: "m2"))) == .appended(3))
        // ID のない断片同士も連結する
        #expect(builder.apply(.messageChunk(ContentChunk(text: "a"))) == .appended(4))
        #expect(builder.apply(.messageChunk(ContentChunk(text: "b"))) == .updated(4))
        #expect(Self.contents(builder) == [
            .agentMessage(text: "こんにちは", messageID: "m1"),
            .thought(text: "考え中", messageID: "m1"),
            .agentMessage(text: "次", messageID: "m1"),
            .agentMessage(text: "別", messageID: "m2"),
            .agentMessage(text: "ab", messageID: nil),
        ])
    }

    /// ツール呼び出しの更新は、同じ ID の項目に nil でない項目だけを当てる。間に別の項目があってもよい
    @Test func toolCallUpdatesAreMerged() {
        var builder = ConversationBuilder()
        builder.apply(.toolCall(Self.call))
        builder.apply(.messageChunk(ContentChunk(text: "読みます")))
        let change = builder.apply(.toolCallUpdate(ToolCallUpdate(
            id: "tool-1", status: .completed, locations: [ToolCallLocation(path: "a.swift", line: 3)], content: [.text("1 行")]
        )))
        #expect(change == .updated(0))
        var expected = Self.call
        expected.status = .completed
        expected.locations = [ToolCallLocation(path: "a.swift", line: 3)]
        expected.content = [.text("1 行")]
        #expect(builder.items[0].content == .toolCall(expected))

        // 知らない ID の更新は捨てる
        #expect(builder.apply(.toolCallUpdate(ToolCallUpdate(id: "nope", status: .failed))) == .none)
        #expect(builder.items.count == 2)
    }

    @Test func permissionRequestStateFollowsDecisionsAndResolution() {
        var builder = ConversationBuilder()
        #expect(builder.apply(.permissionRequest(Self.request)) == .appended(0))
        #expect(builder.items[0].content == .permissionRequest(Self.request, .pending))
        #expect(builder.apply(.permissionDecision("request-1", .rejectOnce)) == .updated(0))
        // 応えた後の取り消しは、応答の記録を残す
        #expect(builder.apply(.permissionRequestResolved("request-1")) == .none)
        #expect(builder.items[0].content == .permissionRequest(Self.request, .decided(.rejectOnce)))

        var other = Self.request
        other.id = "request-2"
        builder.apply(.permissionRequest(other))
        #expect(builder.apply(.permissionRequestResolved("request-2")) == .updated(1))
        #expect(builder.items[1].content == .permissionRequest(other, .resolved))
        #expect(builder.apply(.permissionDecision("unknown", .allowOnce)) == .none)
    }

    /// CLI が終わると、応答を待っていた権限要求は片付いたものになる（もう応えられない）。応えたものは残す
    @Test func terminationResolvesPendingPermissions() {
        var builder = ConversationBuilder()
        var decided = Self.request
        decided.id = "request-0"
        builder.apply(.permissionRequest(decided))
        builder.apply(.permissionDecision("request-0", .allowOnce))
        builder.apply(.permissionRequest(Self.request))
        #expect(builder.apply(.terminated(AgentTermination(reason: .closed))) == .updated(1))
        #expect(Self.contents(builder) == [
            .permissionRequest(decided, .decided(.allowOnce)),
            .permissionRequest(Self.request, .resolved),
        ])

        var crashed = ConversationBuilder()
        crashed.apply(.permissionRequest(Self.request))
        let crash = AgentTermination(reason: .exited(1), diagnostics: nil)
        #expect(crashed.apply(.terminated(crash)) == .appended(1))
        #expect(Self.contents(crashed) == [.permissionRequest(Self.request, .resolved), .notice(.sessionTerminated(crash))])

        // 記録から戻すときにも使う
        var restored = ConversationBuilder([.permissionRequest(Self.request)])
        #expect(restored.resolvePendingPermissions() == [0])
        #expect(restored.resolvePendingPermissions().isEmpty)
    }

    /// エラーで終わったターンと予期しない終了は知らせにする。そのほかの終わりと未知の出来事は項目にしない
    @Test func endingsAndUnknownEvents() {
        var builder = ConversationBuilder()
        #expect(builder.apply(.turnEnded("turn-1", .endTurn)) == .none)
        #expect(builder.apply(.turnEnded("turn-1", .cancelled)) == .none)
        #expect(builder.apply(.unknown) == .none)
        #expect(builder.apply(.other) == .none)
        #expect(builder.apply(.terminated(AgentTermination(reason: .closed))) == .none)
        #expect(builder.apply(.turnEnded("turn-2", .error(message: "API error"))) == .appended(0))
        let crash = AgentTermination(reason: .exited(1), diagnostics: "panic")
        #expect(builder.apply(.terminated(crash)) == .appended(1))
        #expect(Self.contents(builder) == [
            .notice(.turnFailed("turn-2", message: "API error")),
            .notice(.sessionTerminated(crash)),
        ])
    }

    @Test func plansAndSummariesAreAppended() {
        let plan = AgentPlan(entries: [AgentPlan.Entry(content: "読む", status: .inProgress)])
        let summary = TurnSummaryRecord(
            turn: "turn-1", stopReason: .endTurn, start: nil, end: nil,
            comparison: .notRepository, headChanged: false, excluded: []
        )
        let builder = ConversationBuilder([.plan(plan), .plan(plan), .turnSummary(summary)])
        #expect(Self.contents(builder) == [.plan(plan), .plan(plan), .turnSummary(summary)])
    }
}
