import AgentKit
import AppKit
import WorkspaceKit

/// 対話パネルの 1 行の中身（設計書 2.3 の「エージェントの対話パネル」。AG-02）。
///
/// 会話の項目から、行の体裁と本文を作る。純粋な関数で、ビューに依存しない。ツール呼び出し、思考、計画（T65）、
/// 権限要求（T67）、ターンの要約（T70）は、それぞれのタスクで仕上げるまで、1 行の控えめな文で出す。
struct ChatRowContent {
    enum Style: Hashable {
        /// 利用者の発言。背景を付ける
        case user
        /// エージェントの応答（Markdown）
        case agent
        /// ツール呼び出し、思考などの控えめな行
        case secondary
        /// エラーなどの知らせ
        case notice
    }

    var style: Style
    var text: NSAttributedString
    /// 塗るコードブロック（エージェントの応答だけ）
    var codeBlocks: [ChatMarkdown.CodeBlock] = []
}

enum ChatRowPresentation {
    static func content(for content: ConversationItem.Content) -> ChatRowContent {
        switch content {
        case .userMessage(_, let prompt):
            return ChatRowContent(style: .user, text: plain(userText(prompt), font: ChatMarkdown.bodyFont, color: .textColor))
        case .agentMessage(let text, _):
            let rendered = ChatMarkdown.render(text)
            return ChatRowContent(style: .agent, text: rendered.text, codeBlocks: rendered.codeBlocks)
        case .thought(let text, _):
            let font = NSFontManager.shared.convert(ChatMarkdown.bodyFont, toHaveTrait: .italicFontMask)
            return ChatRowContent(style: .secondary, text: plain(text, font: font, color: .secondaryLabelColor))
        case .toolCall(let call):
            return secondary(AgentStrings.toolCall(name: call.name, title: call.title))
        case .plan(let plan):
            let lines = plan.entries.map { entry in "\(planMarker(entry.status)) \(entry.content)" }
            return secondary(lines.joined(separator: "\n"))
        case .permissionRequest(let request, _):
            return secondary(AgentStrings.permissionRequested(title: request.toolCall.title))
        case .turnSummary(let summary):
            return secondary(turnSummaryText(summary))
        case .notice(let notice):
            return ChatRowContent(style: .notice, text: plain(noticeText(notice), font: ChatMarkdown.bodyFont, color: .systemRed))
        }
    }

    /// 利用者の本文。参照はパス（と行）を `@` に続けて出す（入力欄での表し方は T66 で決める）
    static func userText(_ prompt: [PromptContent]) -> String {
        prompt.map { content in
            switch content {
            case .text(let text):
                text
            case .reference(let reference):
                if let lines = reference.lines {
                    "@\(reference.path):\(lines.lowerBound)-\(lines.upperBound)"
                } else {
                    "@\(reference.path)"
                }
            }
        }.joined(separator: "\n")
    }

    static func noticeText(_ notice: ConversationNotice) -> String {
        switch notice {
        case .turnFailed(_, let message):
            AgentStrings.turnFailed(message: message)
        case .sessionTerminated(let termination):
            AgentStrings.sessionTerminated(termination)
        }
    }

    static func turnSummaryText(_ summary: TurnSummaryRecord) -> String {
        switch summary.comparison {
        case .compared(let files):
            AgentStrings.turnChangedFiles(files.count)
        case .notRepository, .notRecorded:
            AgentStrings.turnNotRecorded
        case .failed:
            AgentStrings.turnComparisonFailed
        }
    }

    private static func planMarker(_ status: AgentPlan.Status) -> String {
        switch status {
        case .pending: "○"
        case .inProgress: "◐"
        case .completed: "●"
        }
    }

    private static func secondary(_ text: String) -> ChatRowContent {
        ChatRowContent(style: .secondary, text: plain(text, font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor))
    }

    private static func plain(_ text: String, font: NSFont, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }
}
