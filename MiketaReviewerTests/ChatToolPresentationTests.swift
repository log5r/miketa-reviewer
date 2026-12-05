import AgentKit
import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 会話のツール呼び出し、思考、計画の表示とファイルの参照（T65。AG-02、AG-12、計画 3 の M15）
@MainActor
struct ChatToolPresentationTests {
    static let root = URL(filePath: "/Users/me/project", directoryHint: .isDirectory)
    /// あるファイル（偽物）
    nonisolated static let existing: Set<String> = ["src/a.swift", "README.md", "docs/guide.md"]
    static let links = ChatFileLinks(resolver: FileLocationResolver(rootURL: root)) { existing.contains($0.description) }

    static func path(_ string: String) -> WorkspacePath {
        WorkspacePath(string)!
    }

    /// 本文の中のリンクの、文字列と行き先
    static func linkedRuns(_ text: NSAttributedString) -> [String: FileLocation] {
        var runs: [String: FileLocation] = [:]
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value, let location = links.location(forLink: value) else { return }
            runs[(text.string as NSString).substring(with: range)] = location
        }
        return runs
    }

    static func links(in text: NSAttributedString) -> [String] {
        var runs: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { runs.append((text.string as NSString).substring(with: range)) }
        }
        return runs
    }

    // MARK: - ツールの要約

    @Test(arguments: [
        (ToolKind.read, "Read", "/Users/me/project/src/a.swift", "src/a.swift"),
        (.edit, "Edit", "src/a.swift", "src/a.swift"),
        (.delete, "Delete", "/tmp/outside.txt", "/tmp/outside.txt"),
        (.search, "Grep", "TODO", "TODO"),
        (.execute, "Bash", "swift test", "swift test"),
        (.fetch, "WebFetch", "https://example.com", "https://example.com"),
        (.think, "Task", "Find callers", "Find callers"),
        (.switchMode, "ExitPlanMode", "ExitPlanMode", "ExitPlanMode"),
        (.other, "LS", "LS", "LS"),
    ])
    func summaryPerKind(kind: ToolKind, name: String, title: String, subject: String) {
        let call = ToolCall(id: "1", name: name, kind: kind, title: title, status: .completed)
        #expect(ChatRowPresentation.toolSubject(call, links: Self.links) == subject)
        #expect(ChatRowPresentation.toolSummary(call, links: Self.links) == AgentStrings.toolSummary(kind, name: name, subject: subject))
    }

    /// 種類ごとの言い方が違い、名前だけのものは「使った」にする
    @Test func summariesAreDistinct() {
        let summaries = ToolKind.allCases.map { AgentStrings.toolSummary($0, name: "Tool", subject: "x") }
        #expect(Set(summaries).count == ToolKind.allCases.count)
        #expect(AgentStrings.toolSummary(.read, name: "Read", subject: "Read") == AgentStrings.toolSummary(.other, name: "Read", subject: ""))
    }

    /// 進行中は「…」、失敗は「失敗」を添える
    @Test func summaryShowsTheStatus() {
        var call = ToolCall(id: "1", name: "Bash", kind: .execute, title: "make", status: .inProgress)
        let base = AgentStrings.toolSummary(.execute, name: "Bash", subject: "make")
        #expect(ChatRowPresentation.toolSummary(call, links: nil) == base + "…")
        call.status = .failed
        #expect(ChatRowPresentation.toolSummary(call, links: nil) == base + " — " + AgentStrings.toolFailed)
        call.status = .completed
        #expect(ChatRowPresentation.toolSummary(call, links: nil) == base)
    }

    /// 長いコマンドと複数行のコマンドは、要約では 1 行目を切り、詳細に全体を出す
    @Test func longCommandsAreShortened() {
        let command = "echo start && " + String(repeating: "x", count: 100) + "\nsecond line"
        let call = ToolCall(id: "1", name: "Bash", kind: .execute, title: command, status: .completed)
        let subject = ChatRowPresentation.toolSubject(call, links: nil)
        #expect(subject.hasSuffix("…"))
        #expect(subject.count == ChatRowPresentation.summaryLimit + 1)

        let expanded = ChatRowPresentation.toolCall(call, isExpanded: true, links: nil)
        #expect(expanded.text.string.contains("second line"))
    }

    // MARK: - 折りたたみ

    /// 思考は既定で畳み、題だけを出す。開くと本文を出す
    @Test func thoughtsAreCollapsedByDefault() {
        let collapsed = ChatRowPresentation.content(for: .thought(text: "Let me check the tests.", messageID: nil))
        #expect(collapsed.disclosure == .collapsed)
        #expect(collapsed.text.string == AgentStrings.thought)

        let expanded = ChatRowPresentation.content(for: .thought(text: "Let me check the tests.", messageID: nil), isExpanded: true)
        #expect(expanded.disclosure == .expanded)
        #expect(expanded.text.string == AgentStrings.thought + "\nLet me check the tests.")
    }

    /// ツール呼び出しは、詳細があれば畳める。詳細がなければ折りたためない
    @Test func toolCallsCollapseTheirDetails() {
        let edit = ToolCall(
            id: "1", name: "Edit", kind: .edit, title: "/Users/me/project/src/a.swift", status: .completed,
            locations: [ToolCallLocation(path: "/Users/me/project/src/a.swift")],
            content: [.edit(.replace(path: "/Users/me/project/src/a.swift", oldString: "let a = 1", newString: "let a = 2\nlet b = 3", replaceAll: false))]
        )
        let collapsed = ChatRowPresentation.content(for: .toolCall(edit), links: Self.links)
        #expect(collapsed.disclosure == .collapsed)
        #expect(collapsed.text.string == AgentStrings.toolSummary(.edit, name: "Edit", subject: "src/a.swift"))

        let expanded = ChatRowPresentation.content(for: .toolCall(edit), isExpanded: true, links: Self.links)
        #expect(expanded.disclosure == .expanded)
        #expect(expanded.text.string.hasSuffix("\n− let a = 1\n+ let a = 2\n+ let b = 3"))

        let plain = ToolCall(id: "2", name: "Read", kind: .read, title: "src/a.swift", status: .completed)
        #expect(ChatRowPresentation.content(for: .toolCall(plain), links: Self.links).disclosure == nil)
    }

    /// 出力は詳細に出し、長ければ切る
    @Test func longOutputIsTruncated() {
        let output = String(repeating: "line\n", count: 2000)
        let call = ToolCall(id: "1", name: "Bash", kind: .execute, title: "yes", status: .completed, content: [.text(output)])
        let expanded = ChatRowPresentation.toolCall(call, isExpanded: true, links: nil)
        #expect(expanded.text.string.hasSuffix(AgentStrings.truncated))
        #expect(expanded.text.length < ChatRowPresentation.detailLimit + 200)
    }

    // MARK: - 計画

    @Test func planListsEntriesWithTheirStatus() {
        let plan = AgentPlan(entries: [
            .init(content: "Read the spec", status: .completed),
            .init(content: "Write the code", status: .inProgress),
            .init(content: "Run the tests", status: .pending),
        ])
        let row = ChatRowPresentation.content(for: .plan(plan))
        #expect(row.style == .secondary)
        #expect(row.disclosure == nil)
        let lines = row.text.string.components(separatedBy: "\n")
        #expect(lines.first == AgentStrings.plan)
        #expect(lines.dropFirst().map { $0.components(separatedBy: "\t").last } == ["Read the spec", "Write the code", "Run the tests"])
        // 印は画像の添付で、状態の名前を読み上げる
        var descriptions: [String] = []
        row.text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: row.text.length)) { value, _, _ in
            if let image = (value as? NSTextAttachment)?.image {
                descriptions.append(image.accessibilityDescription ?? "")
            }
        }
        #expect(descriptions == [AgentPlan.Status.completed, .inProgress, .pending].map(AgentStrings.planStatus))
    }

    // MARK: - ファイルの参照

    /// 本文の `path:line` と行番号なしのパスはリンクにする。ないファイル、ワークスペースの外、コードブロックの中はしない
    @Test func referencesInRepliesBecomeLinks() {
        let markdown = """
        Changed `src/a.swift:12` and README.md, not missing.swift:3 or /etc/hosts:1.
        ```
        src/a.swift:40
        ```
        """
        let rendered = ChatMarkdown.render(markdown, links: Self.links)
        #expect(Self.linkedRuns(rendered.text) == [
            "src/a.swift:12": FileLocation(path: Self.path("src/a.swift"), line: 12),
            "README.md": FileLocation(path: Self.path("README.md")),
        ])
        #expect(ChatMarkdown.render(markdown).text.attribute(.link, at: 9, effectiveRange: nil) == nil)
    }

    /// Markdown のリンクの行き先がファイルなら参照に直し、ワークスペースの外やないファイルならリンクを外す。https は残す
    @Test func markdownLinksToFilesAreResolved() {
        let markdown = "[guide](docs/guide.md#L3), [hosts](/etc/hosts), [gone](gone.swift), [site](https://example.com)"
        let text = ChatMarkdown.render(markdown, links: Self.links).text
        #expect(Self.linkedRuns(text) == ["guide": FileLocation(path: Self.path("docs/guide.md"), line: 3)])
        #expect(Self.links(in: text) == ["guide", "site"])

        // ルートのファイルと行（`main.swift` がスキームに見える）も参照にする
        let root = ChatMarkdown.render("[entry](README.md:12), [col](README.md:2:5), [none](gone.swift:1)", links: Self.links).text
        #expect(Self.linkedRuns(root) == [
            "entry": FileLocation(path: Self.path("README.md"), line: 12),
            "col": FileLocation(path: Self.path("README.md"), line: 2, column: 5),
        ])
        #expect(Self.links(in: root) == ["entry", "col"])
    }

    /// ツール呼び出しの要約のパスは、場所へのリンクにする。ワークスペースの外はリンクにしない
    @Test func toolLocationsBecomeLinks() {
        let read = ToolCall(
            id: "1", name: "Read", kind: .read, title: "/Users/me/project/src/a.swift", status: .completed,
            locations: [ToolCallLocation(path: "/Users/me/project/src/a.swift", line: 20)]
        )
        let row = ChatRowPresentation.content(for: .toolCall(read), links: Self.links)
        #expect(Self.linkedRuns(row.text) == ["src/a.swift": FileLocation(path: Self.path("src/a.swift"), line: 20)])

        let outside = ToolCall(
            id: "2", name: "Read", kind: .read, title: "/etc/hosts", status: .completed,
            locations: [ToolCallLocation(path: "/etc/hosts")]
        )
        #expect(Self.links(in: ChatRowPresentation.content(for: .toolCall(outside), links: Self.links).text).isEmpty)

        // 検索の範囲は、詳細に場所として出す
        let search = ToolCall(
            id: "3", name: "Grep", kind: .search, title: "TODO", status: .completed,
            locations: [ToolCallLocation(path: "/Users/me/project/docs/guide.md")]
        )
        let expanded = ChatRowPresentation.content(for: .toolCall(search), isExpanded: true, links: Self.links)
        #expect(Self.linkedRuns(expanded.text) == ["docs/guide.md": FileLocation(path: Self.path("docs/guide.md"))])
    }

    // MARK: - パネル

    private func makePanel() -> AgentPanelViewController {
        let model = AgentPanelModel(area: nil, hosting: nil, isTrusted: { true }, isRepository: { true })
        let panel = AgentPanelViewController(model: model, links: Self.links)
        panel.view.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        panel.view.layoutSubtreeIfNeeded()
        return panel
    }

    private static let thought = ConversationItem(id: 0, content: .thought(text: String(repeating: "Thinking hard. ", count: 30), messageID: nil))

    /// 開閉すると、その行だけを作り直して高さが変わる。新しい会話では畳んだ状態に戻る
    @Test func togglingExpandsTheRow() {
        let panel = makePanel()
        panel.update([Self.thought])
        let collapsedHeight = panel.tableView.rect(ofRow: 0).height
        #expect(panel.disclosure(at: 0) == .collapsed)

        panel.toggleExpansion(ofItemWithID: 0)
        #expect(panel.disclosure(at: 0) == .expanded)
        #expect(panel.lastRebuiltRows == IndexSet(integer: 0))
        #expect(panel.tableView.rect(ofRow: 0).height > collapsedHeight * 2)
        let cell = panel.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? ChatRowCellView
        #expect(cell?.disclosureButton.isHidden == false)
        #expect(cell?.disclosureButton.state == .on)

        // ストリーミングで本文が伸びても、開いたまま
        panel.update([ConversationItem(id: 0, content: .thought(text: "More thoughts", messageID: nil))])
        #expect(panel.disclosure(at: 0) == .expanded)

        // 別の会話（並びが変わった）では畳む
        panel.update([])
        panel.update([Self.thought])
        #expect(panel.disclosure(at: 0) == .collapsed)
    }

    /// ファイルの参照のリンクを押すと、その場所を開く。ほかのリンクは標準の扱いに任せる
    @Test func clickingAReferenceOpensIt() throws {
        let panel = makePanel()
        var opened: [FileLocation] = []
        panel.onOpenLocation = { opened.append($0) }
        let location = FileLocation(path: Self.path("src/a.swift"), line: 12)
        let url = try #require(Self.links.linkURL(for: location))

        #expect(panel.textView(NSTextView(), clickedOnLink: url, at: 0))
        #expect(opened == [location])
        #expect(!panel.textView(NSTextView(), clickedOnLink: URL(string: "https://example.com")!, at: 0))
        #expect(!panel.textView(NSTextView(), clickedOnLink: URL(filePath: "/etc/hosts"), at: 0))
        #expect(opened.count == 1)
    }
}
