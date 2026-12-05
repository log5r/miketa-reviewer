import AppKit
import SyntaxKit

/// 会話の本文の Markdown を整形する（設計書 2.3 の「エージェントの対話パネル」。AG-02）。
///
/// ブロック（見出し、リスト、引用、コードブロック、段落）は行単位で自前で分け、行の中の書式（強調、インラインコード、
/// リンク）は Foundation の解析（`AttributedString(markdown:)` の inline only）に任せる。ストリーミング中は閉じていない
/// コードブロックを、最後までコードとして扱う。コードブロックの色は `ChatCodeHighlighter` が後から塗る。
nonisolated enum ChatMarkdown {
    /// 整形の結果
    struct Rendered {
        var text: NSAttributedString
        /// コードブロックの範囲（UTF-16）と言語。言語が分からなければ nil
        var codeBlocks: [CodeBlock]
    }

    struct CodeBlock: Hashable {
        var range: NSRange
        var language: LanguageID?
    }

    /// 本文の大きさ
    static var bodyFontSize: CGFloat { NSFont.systemFontSize }

    static var bodyFont: NSFont { .systemFont(ofSize: bodyFontSize) }

    static var codeFont: NSFont { .monospacedSystemFont(ofSize: bodyFontSize - 1, weight: .regular) }

    /// コードの背景
    static var codeBackground: NSColor { .quaternarySystemFill }

    /// 見出しの大きさ（レベル 1〜6）
    static func headingFont(level: Int) -> NSFont {
        let sizes: [CGFloat] = [bodyFontSize + 6, bodyFontSize + 4, bodyFontSize + 2, bodyFontSize + 1, bodyFontSize, bodyFontSize]
        return .systemFont(ofSize: sizes[min(max(level, 1), 6) - 1], weight: .bold)
    }

    // MARK: - ブロック

    enum Block: Equatable {
        case heading(level: Int, text: String)
        case listItem(marker: String, indent: Int, text: String)
        case quote(String)
        case code(language: String?, text: String)
        case paragraph(String)
    }

    /// 行をブロックに分ける
    static func blocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: (fence: String, language: String?, lines: [String])?

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph = []
            }
        }

        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = code {
                if trimmed.hasPrefix(open.fence), trimmed.drop(while: { String($0) == String(open.fence.first!) }).allSatisfy(\.isWhitespace) {
                    blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    code?.lines.append(line)
                }
                continue
            }
            if let fence = fence(of: trimmed) {
                flushParagraph()
                let info = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
                let language = info.split(separator: " ").first.map(String.init)
                code = (fence, language?.isEmpty == false ? language : nil, [])
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if let heading = heading(trimmed) {
                flushParagraph()
                blocks.append(heading)
                continue
            }
            if let item = listItem(line) {
                flushParagraph()
                blocks.append(item)
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                blocks.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
                continue
            }
            paragraph.append(line)
        }
        flushParagraph()
        if let open = code {
            // 閉じていない（ストリーミングの途中）
            blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
        }
        return blocks
    }

    private static func fence(of trimmed: String) -> String? {
        for marker in ["```", "~~~"] where trimmed.hasPrefix(marker) {
            let character = marker.first!
            return String(trimmed.prefix { $0 == character })
        }
        return nil
    }

    private static func heading(_ trimmed: String) -> Block? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // 閉じの # を除く
        while text.hasSuffix("#") { text.removeLast() }
        return .heading(level: hashes.count, text: text.trimmingCharacters(in: .whitespaces))
    }

    private static func listItem(_ line: String) -> Block? {
        let indentWidth = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let body = line.drop { $0 == " " || $0 == "\t" }
        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            return .listItem(marker: "•", indent: indentWidth / 2, text: String(body.dropFirst(2)))
        }
        let digits = body.prefix(while: \.isNumber)
        if (1...9).contains(digits.count) {
            let rest = body.dropFirst(digits.count)
            if let delimiter = rest.first, delimiter == "." || delimiter == ")", rest.dropFirst().first == " " {
                return .listItem(marker: "\(digits).", indent: indentWidth / 2, text: String(rest.dropFirst(2)))
            }
        }
        return nil
    }

    // MARK: - 整形

    /// Markdown を整形する。`links` があれば、ファイルの参照をリンクにする（コードブロックの中は除く。T65）
    static func render(_ markdown: String, links: ChatFileLinks? = nil) -> Rendered {
        let output = NSMutableAttributedString()
        var codeBlocks: [CodeBlock] = []
        for (index, block) in blocks(markdown).enumerated() {
            if index > 0 {
                output.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
            }
            switch block {
            case .heading(let level, let text):
                let style = paragraphStyle(spacingBefore: index > 0 ? 6 : 0, spacingAfter: 2)
                output.append(inline(text, baseFont: headingFont(level: level), paragraph: style))
            case .listItem(let marker, let indent, let text):
                let style = NSMutableParagraphStyle()
                let markerWidth: CGFloat = 18
                let leading = CGFloat(indent) * markerWidth
                style.firstLineHeadIndent = leading
                style.headIndent = leading + markerWidth
                style.tabStops = [NSTextTab(textAlignment: .left, location: leading + markerWidth)]
                style.paragraphSpacing = 2
                let item = NSMutableAttributedString(string: "\(marker)\t", attributes: [.font: bodyFont, .foregroundColor: NSColor.secondaryLabelColor])
                item.append(inline(text, baseFont: bodyFont, paragraph: style))
                item.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: item.length))
                output.append(item)
            case .quote(let text):
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = 12
                style.headIndent = 12
                let quote = inline(text, baseFont: bodyFont, paragraph: style)
                quote.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: quote.length))
                output.append(quote)
            case .code(let language, let text):
                let style = paragraphStyle(spacingBefore: 2, spacingAfter: 2)
                let start = output.length
                output.append(NSAttributedString(string: text, attributes: [
                    .font: codeFont,
                    .foregroundColor: NSColor.textColor,
                    .backgroundColor: codeBackground,
                    .paragraphStyle: style,
                ]))
                codeBlocks.append(CodeBlock(range: NSRange(location: start, length: output.length - start), language: language.flatMap(Self.language)))
            case .paragraph(let text):
                output.append(inline(text, baseFont: bodyFont, paragraph: paragraphStyle(spacingBefore: 0, spacingAfter: 4)))
            }
        }
        links?.apply(to: output, excluding: codeBlocks.map(\.range))
        return Rendered(text: output, codeBlocks: codeBlocks)
    }

    private static func paragraphStyle(spacingBefore: CGFloat, spacingAfter: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        return style
    }

    /// 行の中の書式。解析できなければ文字のまま
    static func inline(_ text: String, baseFont: NSFont, paragraph: NSParagraphStyle) -> NSMutableAttributedString {
        let base: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph]
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            return NSMutableAttributedString(string: text, attributes: base)
        }
        let output = NSMutableAttributedString()
        for run in parsed.runs {
            var attributes = base
            let intent = run.inlinePresentationIntent ?? []
            var font = baseFont
            if intent.contains(.code) {
                font = .monospacedSystemFont(ofSize: baseFont.pointSize - 1, weight: .regular)
                attributes[.backgroundColor] = codeBackground
            }
            var traits: NSFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            if !traits.isEmpty {
                let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
                font = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
            }
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            attributes[.font] = font
            if let link = run.link {
                attributes[.link] = link
            }
            output.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return output
    }

    // MARK: - 言語

    /// コードブロックの情報文字列の別名（拡張子でないもの）
    private static let languageAliases: [String: String] = [
        "python": "py", "python3": "py", "javascript": "js", "node": "js", "typescript": "ts",
        "shell": "sh", "console": "sh", "zsh": "zsh", "bash": "sh", "objc": "m", "objective-c": "m", "objectivec": "m",
        "c++": "cpp", "rust": "rs", "golang": "go", "markdown": "md", "yml": "yaml",
    ]

    /// 情報文字列（`swift`、`python` など）の言語
    static func language(_ info: String) -> LanguageID? {
        let name = info.lowercased()
        let fileExtension = languageAliases[name] ?? name
        return LanguageRegistry.language(forFileName: "code.\(fileExtension)")
    }
}
