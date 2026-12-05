import AgentKit
import AppKit
import WorkspaceKit

/// 対話パネルの 1 行の中身（設計書 2.3 の「エージェントの対話パネル」。AG-02）。
///
/// 会話の項目から、行の体裁と本文を作る。純粋な関数で、ビューに依存しない。思考とツール呼び出しは折りたためる行にし
/// （既定は畳む。T65）、計画は状態の印つきの一覧にする。権限要求（T67）は選択肢のボタンつきの行、ターンの要約（T70）は
/// 変更されたファイルの一覧（パスはそのターンの差分を開くリンク）にする。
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
        /// 権限要求（T67）
        case permission
    }

    /// 折りたたみ（T65）
    enum Disclosure: Hashable {
        case collapsed
        case expanded
    }

    var style: Style
    var text: NSAttributedString
    /// 塗るコードブロック（エージェントの応答だけ）
    var codeBlocks: [ChatMarkdown.CodeBlock] = []
    /// 折りたためる行なら、その状態。折りたためない行は nil
    var disclosure: Disclosure?
    /// 本文の下に出すボタン（応答を待っている権限要求。T67）
    var permissionChoices: [PermissionChoice] = []
    /// 選択肢の前に「差分を表示」を出すか（応答を待っている編集の提案。T68）
    var showsProposalDiff = false
    /// 「このセッション全体の変更を表示」を出すか（ターンの要約。T70）
    var showsSessionChanges = false

    /// 本文の下にボタンの列があるか
    var hasButtons: Bool {
        !permissionChoices.isEmpty || showsProposalDiff || showsSessionChanges
    }
}

enum ChatRowPresentation {
    /// 詳細に出すツールの出力と編集の長さの上限（文字数）。超えた分は省く
    static let detailLimit = 4000
    /// 要約に出すコマンドの長さの上限
    static let summaryLimit = 80

    static var secondaryFont: NSFont { .systemFont(ofSize: NSFont.smallSystemFontSize) }
    static var detailFont: NSFont { .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular) }

    /// - Parameters:
    ///   - isExpanded: 折りたためる行（思考、ツール呼び出し）を開いているか
    ///   - links: ファイルの参照をリンクにする（T65）。nil ならリンクにしない
    /// 権限要求の編集の提案の要約（T68）。ファイル名と、計算していれば追加・削除の行数
    struct ProposalInfo: Equatable {
        var name: String
        var summary: EditProposalSummary?
    }

    static func content(
        for content: ConversationItem.Content, isExpanded: Bool = false, links: ChatFileLinks? = nil, proposal: ProposalInfo? = nil
    ) -> ChatRowContent {
        switch content {
        case .userMessage(_, let prompt):
            return ChatRowContent(style: .user, text: plain(userText(prompt), font: ChatMarkdown.bodyFont, color: .textColor))
        case .agentMessage(let text, _):
            let rendered = ChatMarkdown.render(text, links: links)
            return ChatRowContent(style: .agent, text: rendered.text, codeBlocks: rendered.codeBlocks)
        case .thought(let text, _):
            return thought(text, isExpanded: isExpanded)
        case .toolCall(let call):
            return toolCall(call, isExpanded: isExpanded, links: links)
        case .plan(let plan):
            return ChatRowContent(style: .secondary, text: planText(plan))
        case .permissionRequest(let request, let state):
            return permission(request, state: state, isExpanded: isExpanded, links: links, proposal: proposal)
        case .turnSummary(let summary):
            return turnSummary(summary, isExpanded: isExpanded)
        case .notice(let notice):
            return ChatRowContent(style: .notice, text: plain(noticeText(notice), font: ChatMarkdown.bodyFont, color: .systemRed))
        }
    }

    /// 利用者の本文。参照は入力欄と同じメンション（`@path#L2-4`）で出す（T66）。入力欄から送った本文は、メンションの
    /// 前後の空白を文字に含むのでそのままつなぐ。間に空白がなければ空白を挟む
    static func userText(_ prompt: [PromptContent]) -> String {
        var result = ""
        for content in prompt {
            let piece = switch content {
            case .text(let text): text
            case .reference(let reference): PromptMentions.mention(for: reference)
            }
            if let last = result.last, let first = piece.first, !last.isWhitespace, !first.isWhitespace {
                result += " "
            }
            result += piece
        }
        return result
    }

    static func noticeText(_ notice: ConversationNotice) -> String {
        switch notice {
        case .turnFailed(_, let message):
            AgentStrings.turnFailed(message: message)
        case .sessionTerminated(let termination):
            AgentStrings.sessionTerminated(termination)
        }
    }

    // MARK: - ターンの要約（T70）

    /// 畳んでいるときに出すファイルの数。超えた分は「ほか n 個」にし、折りたたみを開くと全部を出す
    static let turnFileLimit = 10
    /// 除いたファイルとして名前を出す数
    static let excludedLimit = 3
    /// ターンのファイルのリンクのスキーム
    static let turnFileLinkScheme = "miketa-turn-file"

    /// ターンの要約。変更されたファイルの一覧（パスはそのターンでの変更を開くリンク）、HEAD の変化と除いたファイルの注記、
    /// 「このセッション全体の変更を表示」。記録しなかった・比べられなかったときは 1 行の文
    static func turnSummary(_ summary: TurnSummaryRecord, isExpanded: Bool) -> ChatRowContent {
        guard case .compared(let files) = summary.comparison else {
            return secondary(turnSummaryText(summary))
        }
        let output = NSMutableAttributedString()
        func appendLine(_ text: NSAttributedString) {
            if output.length > 0 { output.append(plain("\n", font: secondaryFont, color: .secondaryLabelColor)) }
            output.append(text)
        }
        appendLine(plain(turnSummaryText(summary), font: secondaryFont, color: .secondaryLabelColor))
        let isCollapsible = files.count > turnFileLimit
        let shown = isCollapsible && !isExpanded ? Array(files.prefix(turnFileLimit)) : files
        for (index, file) in shown.enumerated() {
            appendLine(turnFileLine(file, link: turnFileLink(turn: summary.turn, fileIndex: index)))
        }
        if shown.count < files.count {
            appendLine(plain(AgentStrings.turnMoreFiles(files.count - shown.count), font: secondaryFont, color: .secondaryLabelColor))
        }
        if summary.headChanged {
            appendLine(plain(AgentStrings.turnHeadChanged, font: secondaryFont, color: .secondaryLabelColor))
        }
        if !summary.excluded.isEmpty {
            appendLine(plain(excludedText(summary.excluded), font: secondaryFont, color: .secondaryLabelColor))
        }
        return ChatRowContent(
            style: .secondary,
            text: output,
            disclosure: isCollapsible ? (isExpanded ? .expanded : .collapsed) : nil,
            showsSessionChanges: summary.start != nil && summary.end != nil
        )
    }

    /// 要約の 1 行目
    static func turnSummaryText(_ summary: TurnSummaryRecord) -> String {
        switch summary.comparison {
        case .compared(let files):
            files.isEmpty ? AgentStrings.turnNoChanges : AgentStrings.turnChangedFiles(files.count)
        case .notRepository, .notRecorded:
            AgentStrings.turnNotRecorded
        case .failed:
            AgentStrings.turnComparisonFailed
        }
    }

    /// ファイルの 1 行。状態の語とパス（名前変更・コピーは「元 → 先」）。パスはリンク
    static func turnFileLine(_ file: TurnSummaryRecord.ChangedFile, link: URL?) -> NSAttributedString {
        let line = NSMutableAttributedString(attributedString: plain(
            AgentStrings.turnFileKind(file.kind) + "  ", font: secondaryFont, color: .secondaryLabelColor
        ))
        let path = file.oldPath.map { "\($0) → \(file.path)" } ?? file.path
        var attributes: [NSAttributedString.Key: Any] = [.font: secondaryFont, .foregroundColor: NSColor.secondaryLabelColor]
        if let link {
            attributes[.link] = link
        }
        line.append(NSAttributedString(string: path, attributes: attributes))
        return line
    }

    /// 記録から除いたファイルの注記。名前は 3 個まで、ほかは件数
    static func excludedText(_ excluded: [String]) -> String {
        let names = ListFormatter.localizedString(byJoining: Array(excluded.prefix(excludedLimit)))
        let rest = excluded.count - min(excluded.count, excludedLimit)
        return AgentStrings.turnExcludedFiles(names, more: rest)
    }

    /// ターンのファイルのリンク（`miketa-turn-file:<番号>?turn=<ターンの ID>`）
    static func turnFileLink(turn: TurnID, fileIndex: Int) -> URL? {
        var components = URLComponents()
        components.scheme = turnFileLinkScheme
        components.path = String(fileIndex)
        components.queryItems = [URLQueryItem(name: "turn", value: turn.rawValue)]
        return components.url
    }

    /// リンクの値（URL か文字列）をターンとファイルの番号に戻す。ターンのファイルのリンクでなければ nil
    static func turnFile(forLink link: Any) -> (turn: TurnID, fileIndex: Int)? {
        let url: URL? = switch link {
        case let url as URL: url
        case let string as String: URL(string: string)
        default: nil
        }
        guard let url, url.scheme == turnFileLinkScheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let index = Int(components.path), index >= 0,
              let turn = components.queryItems?.first(where: { $0.name == "turn" })?.value
        else { return nil }
        return (TurnID(rawValue: turn), index)
    }

    // MARK: - 思考

    /// 思考。畳んでいれば題だけ、開いていれば題と本文（斜体）
    static func thought(_ text: String, isExpanded: Bool) -> ChatRowContent {
        let output = NSMutableAttributedString(attributedString: plain(AgentStrings.thought, font: secondaryFont, color: .secondaryLabelColor))
        if isExpanded {
            let font = NSFontManager.shared.convert(secondaryFont, toHaveTrait: .italicFontMask)
            output.append(plain("\n" + text.trimmingCharacters(in: .whitespacesAndNewlines), font: font, color: .secondaryLabelColor))
        }
        return ChatRowContent(style: .secondary, text: output, disclosure: isExpanded ? .expanded : .collapsed)
    }

    // MARK: - ツール呼び出し

    /// ツール呼び出しの要約の対象（パス、コマンド、検索の語など）。ワークスペースの中のパスは相対パスにする
    static func toolSubject(_ call: ToolCall, links: ChatFileLinks?) -> String {
        switch call.kind {
        case .read, .edit, .delete, .move:
            if let path = links?.resolver.workspacePath(for: call.title) {
                return path.description
            }
            return call.title
        case .execute:
            let firstLine = call.title.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let isShortened = firstLine.count > summaryLimit || firstLine.count < call.title.count
            return isShortened ? String(firstLine.prefix(summaryLimit)) + "…" : firstLine
        default:
            return call.title
        }
    }

    /// ツール呼び出しの要約の文。状態が進行中なら「…」を、失敗なら「失敗」を添える
    static func toolSummary(_ call: ToolCall, links: ChatFileLinks?) -> String {
        let summary = AgentStrings.toolSummary(call.kind, name: call.name, subject: toolSubject(call, links: links))
        switch call.status {
        case .pending, .inProgress: return summary + "…"
        case .completed: return summary
        case .failed: return summary + " — " + AgentStrings.toolFailed
        }
    }

    /// ツール呼び出しの行。要約の 1 行と、開いたときの詳細（場所、コマンド、編集、出力）。
    /// 要約の中のパスは、場所の最初の参照へのリンクにする
    static func toolCall(_ call: ToolCall, isExpanded: Bool, links: ChatFileLinks?) -> ChatRowContent {
        let summary = toolSummary(call, links: links)
        let output = NSMutableAttributedString(attributedString: plain(summary, font: secondaryFont, color: .secondaryLabelColor))
        if call.status == .failed, let range = summary.range(of: AgentStrings.toolFailed, options: .backwards) {
            output.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(range, in: summary))
        }
        let references = call.locations.compactMap { location -> (FileLocation, URL)? in
            guard let reference = links?.resolver.location(path: location.path, line: location.line),
                  let url = links?.linkURL(for: reference) else { return nil }
            return (reference, url)
        }
        if let (reference, url) = references.first, let range = summary.range(of: reference.path.description) {
            output.addAttribute(.link, value: url, range: NSRange(range, in: summary))
        }
        let details = toolDetails(call, references: references, links: links)
        guard details.length > 0 else {
            return ChatRowContent(style: .secondary, text: output)
        }
        if isExpanded {
            output.append(NSAttributedString(string: "\n", attributes: [.font: secondaryFont]))
            output.append(details)
        }
        return ChatRowContent(style: .secondary, text: output, disclosure: isExpanded ? .expanded : .collapsed)
    }

    /// 権限要求の行（T67。AG-06）。題（ツール呼び出しの要約）と、応答を待つ間は詳細（コマンド、編集）とボタンを出す。
    /// 応えた後は状態を添え、詳細は折りたためる行にする
    static func permission(
        _ request: PermissionRequest, state: PermissionRequestState, isExpanded: Bool, links: ChatFileLinks?, proposal: ProposalInfo? = nil
    ) -> ChatRowContent {
        let call = request.toolCall
        let summary = AgentStrings.toolSummary(call.kind, name: call.name, subject: toolSubject(call, links: links))
        let title = AgentStrings.permissionRequested(title: summary)
        let output = NSMutableAttributedString(attributedString: plain(title, font: .boldSystemFont(ofSize: NSFont.systemFontSize), color: .labelColor))
        let isPending = state == .pending
        if let proposal {
            output.append(plain("\n", font: secondaryFont, color: .secondaryLabelColor))
            output.append(proposalSummary(proposal))
        }
        if let status = permissionStatus(state) {
            output.append(plain("\n" + status, font: secondaryFont, color: .secondaryLabelColor))
        }
        let references = call.locations.compactMap { location -> (FileLocation, URL)? in
            guard let reference = links?.resolver.location(path: location.path, line: location.line),
                  let url = links?.linkURL(for: reference) else { return nil }
            return (reference, url)
        }
        let details = toolDetails(call, references: references, links: links)
        let showsDetails = details.length > 0 && (isPending || isExpanded)
        if showsDetails {
            output.append(NSAttributedString(string: "\n", attributes: [.font: secondaryFont]))
            output.append(details)
        }
        let disclosure: ChatRowContent.Disclosure? = isPending || details.length == 0 ? nil : (isExpanded ? .expanded : .collapsed)
        return ChatRowContent(
            style: .permission, text: output, disclosure: disclosure,
            permissionChoices: isPending ? PermissionChoice.choices(for: request) : [],
            showsProposalDiff: isPending && proposal != nil
        )
    }

    /// 編集の提案の要約の行（「a.swift  +3 −1」。行数は緑と赤）。行数を計算するまでは名前だけ
    static func proposalSummary(_ proposal: ProposalInfo) -> NSAttributedString {
        let output = NSMutableAttributedString(attributedString: plain(proposal.name, font: secondaryFont, color: .secondaryLabelColor))
        if let summary = proposal.summary {
            output.append(plain("  ", font: secondaryFont, color: .secondaryLabelColor))
            output.append(plain("+\(summary.addedLines)", font: secondaryFont, color: .systemGreen))
            output.append(plain(" ", font: secondaryFont, color: .secondaryLabelColor))
            output.append(plain("−\(summary.removedLines)", font: secondaryFont, color: .systemRed))
        }
        return output
    }

    /// 応えた後の状態の文。待っている間は nil
    static func permissionStatus(_ state: PermissionRequestState) -> String? {
        switch state {
        case .pending:
            nil
        case .decided(.allow(let always, _)):
            always ? AgentStrings.permissionAllowedAlways : AgentStrings.permissionAllowed
        case .decided(.reject(_, let reason)):
            reason.map(AgentStrings.permissionDenied(reason:)) ?? AgentStrings.permissionDenied
        case .resolved:
            AgentStrings.permissionWithdrawn
        }
    }

    /// 開いたときの詳細。なければ空
    static func toolDetails(_ call: ToolCall, references: [(FileLocation, URL)], links: ChatFileLinks?) -> NSAttributedString {
        var sections: [NSAttributedString] = []
        // 場所が 2 つ以上あるか、要約がパスでない（検索の範囲など）ときは、場所を並べる
        let summaryIsPath = [.read, .edit, .delete, .move].contains(call.kind)
        if references.count > 1 || (!summaryIsPath && !references.isEmpty) {
            let list = NSMutableAttributedString()
            for (index, (reference, url)) in references.enumerated() {
                if index > 0 { list.append(detail("\n")) }
                let label = reference.line.map { "\(reference.path):\($0)" } ?? reference.path.description
                let item = NSMutableAttributedString(attributedString: detail(label))
                item.addAttribute(.link, value: url, range: NSRange(location: 0, length: item.length))
                list.append(item)
            }
            sections.append(list)
        }
        if call.kind == .execute, toolSubject(call, links: links) != call.title {
            sections.append(detail(truncated(call.title)))
        }
        for content in call.content {
            switch content {
            case .text(let text):
                let trimmed = text.trimmingCharacters(in: .newlines)
                if !trimmed.isEmpty {
                    sections.append(detail(truncated(trimmed)))
                }
            case .edit(.replace(_, let oldString, let newString, _)):
                let edit = NSMutableAttributedString()
                edit.append(detail(prefixed(oldString, with: "− "), color: .systemRed))
                edit.append(detail("\n"))
                edit.append(detail(prefixed(newString, with: "+ "), color: .systemGreen))
                sections.append(edit)
            case .edit(.write(_, let content)):
                sections.append(detail(prefixed(content, with: "+ "), color: .systemGreen))
            }
        }
        let output = NSMutableAttributedString()
        for (index, section) in sections.enumerated() {
            if index > 0 { output.append(detail("\n")) }
            output.append(section)
        }
        return output
    }

    /// 長い文字列を上限（文字数）で切り、省いたことを添える
    static func truncated(_ text: String) -> String {
        guard text.utf16.count > detailLimit, text.count > detailLimit else { return text }
        return String(text.prefix(detailLimit)) + "\n" + AgentStrings.truncated
    }

    /// 行ごとに印を付ける（編集の差分の − と +）
    private static func prefixed(_ text: String, with marker: String) -> String {
        truncated(text).split(separator: "\n", omittingEmptySubsequences: false).map { marker + $0 }.joined(separator: "\n")
    }

    private static func detail(_ text: String, color: NSColor = .secondaryLabelColor) -> NSAttributedString {
        plain(text, font: detailFont, color: color)
    }

    // MARK: - 計画

    /// 計画の一覧。題と、状態の印（SF Symbols）つきの項目。進行中は太字、済んだものは淡くする
    static func planText(_ plan: AgentPlan) -> NSAttributedString {
        let output = NSMutableAttributedString(string: AgentStrings.plan, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        let style = NSMutableParagraphStyle()
        style.headIndent = 18
        style.tabStops = [NSTextTab(textAlignment: .left, location: 18)]
        for entry in plan.entries {
            let font: NSFont = entry.status == .inProgress
                ? .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                : secondaryFont
            let color: NSColor = entry.status == .completed ? .tertiaryLabelColor : .labelColor
            let line = NSMutableAttributedString(string: "\n", attributes: [.font: font])
            line.append(planMarker(entry.status, font: font))
            line.append(NSAttributedString(string: "\t" + entry.content, attributes: [.font: font, .foregroundColor: color]))
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            output.append(line)
        }
        return output
    }

    /// 計画の項目の状態の印。読み上げでは状態の名前になる
    static func planMarker(_ status: AgentPlan.Status, font: NSFont) -> NSAttributedString {
        let symbol = switch status {
        case .pending: "circle"
        case .inProgress: "circle.lefthalf.filled"
        case .completed: "checkmark.circle.fill"
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: AgentStrings.planStatus(status))?
            .withSymbolConfiguration(configuration)
        else {
            return NSAttributedString(string: AgentStrings.planStatus(status), attributes: [.font: font])
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        // 文字の中心に揃える
        let y = (font.capHeight - image.size.height) / 2
        attachment.bounds = NSRect(x: 0, y: y, width: image.size.width, height: image.size.height)
        let marker = NSMutableAttributedString(attachment: attachment)
        marker.addAttributes([.font: font, .foregroundColor: status == .completed ? NSColor.systemGreen : NSColor.secondaryLabelColor],
                             range: NSRange(location: 0, length: marker.length))
        return marker
    }

    private static func secondary(_ text: String) -> ChatRowContent {
        ChatRowContent(style: .secondary, text: plain(text, font: secondaryFont, color: .secondaryLabelColor))
    }

    private static func plain(_ text: String, font: NSFont, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    }
}
