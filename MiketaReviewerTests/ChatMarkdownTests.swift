import AppKit
@testable import MiketaReviewer
import SyntaxKit
import Testing

/// 会話の Markdown の整形とコードブロックの塗り分け（T64。AG-02、設計書 2.3）
@MainActor
struct ChatMarkdownTests {
    private func font(_ text: NSAttributedString, at substring: String) throws -> NSFont {
        let range = (text.string as NSString).range(of: substring)
        try #require(range.location != NSNotFound)
        return try #require(text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
    }

    @Test func splitsBlocks() {
        let markdown = """
        # Title
        Some *text*
        continues here.

        - one
          - nested
        1. first
        > quoted
        ```swift
        let x = 1
        ```
        """
        #expect(ChatMarkdown.blocks(markdown) == [
            .heading(level: 1, text: "Title"),
            .paragraph("Some *text*\ncontinues here."),
            .listItem(marker: "•", indent: 0, text: "one"),
            .listItem(marker: "•", indent: 1, text: "nested"),
            .listItem(marker: "1.", indent: 0, text: "first"),
            .quote("quoted"),
            .code(language: "swift", text: "let x = 1"),
        ])
    }

    /// ストリーミングの途中で閉じていないコードブロックは、最後までコードとして扱う
    @Test func unclosedFenceIsCodeUntilTheEnd() {
        #expect(ChatMarkdown.blocks("Look:\n```py\nprint(1)\nprint(2") == [
            .paragraph("Look:"),
            .code(language: "py", text: "print(1)\nprint(2"),
        ])
        // 「#」の後に空白のない行は見出しにしない
        #expect(ChatMarkdown.blocks("#tag") == [.paragraph("#tag")])
    }

    @Test func rendersHeadingsAndInlineStyles() throws {
        let rendered = ChatMarkdown.render("## Plan\nUse **bold**, *italic*, `code` and [docs](https://example.com).")
        let text = rendered.text
        #expect(text.string == "Plan\nUse bold, italic, code and docs.")

        let heading = try font(text, at: "Plan")
        #expect(heading.pointSize > ChatMarkdown.bodyFont.pointSize)
        #expect(heading.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(try font(text, at: "bold").fontDescriptor.symbolicTraits.contains(.bold))
        #expect(try font(text, at: "italic").fontDescriptor.symbolicTraits.contains(.italic))
        #expect(try font(text, at: "code").fontDescriptor.symbolicTraits.contains(.monoSpace))

        let link = (text.string as NSString).range(of: "docs")
        #expect(text.attribute(.link, at: link.location, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
    }

    @Test func rendersListsWithMarkers() {
        let text = ChatMarkdown.render("- apple\n2. banana").text.string
        #expect(text == "•\tapple\n2.\tbanana")
    }

    /// 言語つきのコードブロックは、範囲と言語を返す。別名（python）と拡張子（rs）の両方を受け付ける
    @Test func codeBlocksCarryTheirLanguage() throws {
        let rendered = ChatMarkdown.render("Before\n```python\nx = 1\n```\n```\nplain\n```\n```rs\nfn main() {}\n```")
        #expect(rendered.codeBlocks.map(\.language) == [.python, nil, .rust])
        let first = try #require(rendered.codeBlocks.first)
        #expect((rendered.text.string as NSString).substring(with: first.range) == "x = 1")
        #expect(try font(rendered.text, at: "x = 1").fontDescriptor.symbolicTraits.contains(.monoSpace))
        #expect(ChatMarkdown.language("Swift") == .swift)
        #expect(ChatMarkdown.language("unknown-language") == nil)
    }

    /// コードブロックはエディタと同じテーマの色で塗る
    @Test func highlightsCodeBlocks() async throws {
        let rendered = ChatMarkdown.render("```swift\nlet value = \"text\"\n```")
        let blocks = ChatCodeHighlighter.blocks(in: rendered.text, codeBlocks: rendered.codeBlocks)
        let runs = await ChatCodeHighlighter.runs(for: blocks, highlighter: SyntaxHighlighter())
        let text = NSMutableAttributedString(attributedString: rendered.text)
        ChatCodeHighlighter.apply(runs, to: text)

        let keyword = (text.string as NSString).range(of: "let")
        let string = (text.string as NSString).range(of: "\"text\"")
        #expect(text.attribute(.foregroundColor, at: keyword.location, effectiveRange: nil) as? NSColor == SyntaxTheme.standard.color(for: .keyword))
        #expect(text.attribute(.foregroundColor, at: string.location, effectiveRange: nil) as? NSColor == SyntaxTheme.standard.color(for: .string))
    }

    /// 会話の描画の費用（計画 3 の D13、設計書 11 章）。ストリーミング中は届くたびに最後の項目の全体を整形し直すので、
    /// 長い応答（コードブロックを含む約 1 万字）の整形 1 回が、1 フレーム（16 ms）より十分に短いことを確かめる
    @Test func renderingALongReplyIsFast() {
        let paragraph = "This is **important** text with `inline code` and a [link](https://example.com). "
        var markdown = "# Summary\n\n"
        for index in 0..<40 {
            markdown += String(repeating: paragraph, count: 3) + "\n\n- item \(index)\n- another item\n\n"
            if index % 8 == 0 {
                markdown += "```swift\nfunc f\(index)() -> Int {\n    return \(index)\n}\n```\n\n"
            }
        }
        _ = ChatMarkdown.render(markdown)
        let clock = ContinuousClock()
        let iterations = 10
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                _ = ChatMarkdown.render(markdown)
            }
        }
        let perRender = elapsed / iterations
        print("ChatMarkdown.render: \(markdown.utf16.count) UTF-16 units, \(perRender) per render")
        #expect(perRender < .milliseconds(100))
    }
}
