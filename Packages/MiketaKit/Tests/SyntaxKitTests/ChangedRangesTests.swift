import Foundation
@testable import SyntaxKit
import Testing

/// 増分パースで構文が変わった範囲（`SyntaxTree.changedRanges`。設計書 8.3）。
///
/// エディタ（設計書 8.1）は、変わった範囲と編集した行の全体だけを塗り直す。その前提として、
/// 塗り直す範囲の外では、編集の前の色（位置をずらしたもの）と編集の後の色が一致することを確かめる。
struct ChangedRangesTests {
    private let highlighter = SyntaxHighlighter()

    private static let swiftSource = """
        import Foundation

        /// Greets someone.
        func greet(name: String) -> Int {
            let count = 42 + 1.5
            if name == "hi" {
                print(true, nil)
            }
            return count
        }
        // end */

        struct Point {
            var x = 0
            var y = 0
        }
        """

    @Test func fullParseReportsTheWholeDocument() async throws {
        let tree = try await highlighter.parse(Self.swiftSource, language: .swift)
        #expect(tree.changedRanges == [0..<tree.utf16Length])
        let empty = try await highlighter.parse("", language: .swift)
        #expect(empty.changedRanges.isEmpty)
    }

    /// `/*` を入れると、後ろの `*/` までがコメントになる。変わった範囲は離れた行まで届く
    @Test func openingABlockCommentChangesTheRestOfTheDocument() async throws {
        let text = Self.swiftSource
        let tree = try await highlighter.parse(text, language: .swift)
        let insertion = try #require(HighlightTestSupport.range(of: "func greet", in: text)).lowerBound
        let newText = insert("/*", at: insertion, in: text)
        let edited = try await highlighter.reparse(
            tree, edit: TextEdit(range: insertion..<insertion, replacementLength: 2), newText: newText
        )
        let covered = IndexSet(ranges: edited.changedRanges)
        let farLine = try #require(HighlightTestSupport.range(of: "return count", in: newText))
        #expect(covered.contains(integersIn: farLine))
        assertWellFormed(edited.changedRanges, length: edited.utf16Length)
    }

    /// 識別子の中の入力では、変わった範囲は編集の付近に収まる
    @Test func typingInsideAnIdentifierChangesLittle() async throws {
        let text = Self.swiftSource
        let tree = try await highlighter.parse(text, language: .swift)
        let insertion = try #require(HighlightTestSupport.range(of: "count = 42", in: text)).lowerBound + 2
        let newText = insert("x", at: insertion, in: text)
        let edited = try await highlighter.reparse(
            tree, edit: TextEdit(range: insertion..<insertion, replacementLength: 1), newText: newText
        )
        let covered = IndexSet(ranges: edited.changedRanges)
        let structPoint = try #require(HighlightTestSupport.range(of: "struct Point", in: newText))
        #expect(!covered.intersects(integersIn: structPoint))
        assertWellFormed(edited.changedRanges, length: edited.utf16Length)
    }

    /// 編集を重ねても、変わった範囲と編集した行の外では、前の色をずらしたものと後の色が一致する
    @Test(arguments: [LanguageID.swift, .json, .python, .markdown, .javaScript, .yaml])
    func colorsOutsideTheRepaintedRangeDoNotChange(language: LanguageID) async throws {
        let pieces: [String] = switch language {
        case .swift: ["/*", "*/", "\"", "\"\"\"", "let ", "x", " = ", "\n", "\r\n", "{", "}", "// ", "1", "#if ", "@"]
        case .json: ["{", "}", "[", "]", "\"", "\"k\"", ": ", "1", ", ", "\n", "true"]
        case .python: ["\"\"\"", "'", "#", "def ", "x", "(", ")", ":", "\n", "    ", "1"]
        case .javaScript: ["`", "${", "}", "/*", "*/", "'", "/a+/", "x", "\n", "const ", "// ", "("]
        case .yaml: [": ", "- ", "\"", "#", "\n", "  ", "a", "|", "1", "{", "}"]
        default: ["# ", "```", "\n", "- ", "> ", "x", "    ", "[a]: b", "***"]
        }
        var text = switch language {
        case .swift: Self.swiftSource
        case .json: #"{"a": [1, 2, {"b": "c"}],\n "d": null,\n "e": "f"}"#
        case .python: "def f(x):\n    \"\"\"doc\"\"\"\n    return x  # c\n\nclass A:\n    pass\n"
        case .javaScript: "const a = `x ${b} y`;\n// c\nfunction f(x) {\n  return /re/.test(x) ? 'a' : 2;\n}\n"
        case .yaml: "a: 1\nb:\n  - \"x\"\n  - y # c\nc: |\n  text\n"
        default: "# Title\n\n- a\n- b\n\n> quote\n\n```\ncode\n```\n\n[x]: http://e\n"
        }
        var generator = SeededGenerator(seed: 7 + UInt64(language.rawValue.utf8.count))
        var tree = try await highlighter.parse(text, language: language)
        var before = try await kinds(tree)

        for _ in 0..<150 {
            var units = Array(text.utf16)
            let boundaries = HighlightTestSupport.characterBoundaries(of: text)
            let start = boundaries.randomElement(using: &generator)!
            let end = boundaries.filter { $0 >= start && $0 <= start + 6 }.randomElement(using: &generator)!
            let replacement = (0..<Int.random(in: 0...2, using: &generator))
                .map { _ in pieces.randomElement(using: &generator)! }.joined()
            units.replaceSubrange(start..<end, with: Array(replacement.utf16))
            let newText = String(decoding: units, as: UTF16.self)
            let edit = TextEdit(range: start..<end, replacementLength: replacement.utf16.count)

            tree = try await highlighter.reparse(tree, edit: edit, newText: newText)
            assertWellFormed(tree.changedRanges, length: tree.utf16Length)
            let after = try await kinds(tree)

            // 塗り直す範囲: 構文が変わった範囲と、編集後の範囲を含む行の全体
            var repainted = IndexSet(ranges: tree.changedRanges)
            repainted.insert(integersIn: lineRange(containing: edit.newRange, in: units))
            for position in 0..<after.count where !repainted.contains(position) {
                let old = position < edit.newRange.lowerBound ? position : position - edit.changeInLength
                #expect(before[old] == after[position], "位置 \(position) の色が塗り直す範囲の外で変わった")
            }
            text = newText
            before = after
        }
    }

    // MARK: - 補助

    private func insert(_ string: String, at offset: Int, in text: String) -> String {
        var units = Array(text.utf16)
        units.insert(contentsOf: Array(string.utf16), at: offset)
        return String(decoding: units, as: UTF16.self)
    }

    /// 位置ごとの種別（塗らない位置は nil）
    private func kinds(_ tree: SyntaxTree) async throws -> [TokenKind?] {
        var result = [TokenKind?](repeating: nil, count: tree.utf16Length)
        for run in try await highlighter.highlights(tree, in: 0..<tree.utf16Length) {
            for position in run.range { result[position] = run.kind }
        }
        return result
    }

    /// `range` を含む行の全体（改行を含む）。CR、LF、CRLF のどれも区切り
    private func lineRange(containing range: Range<Int>, in units: [UInt16]) -> Range<Int> {
        let cr = UInt16(UInt8(ascii: "\r")), lf = UInt16(UInt8(ascii: "\n"))
        var start = min(range.lowerBound, units.count)
        while start > 0, units[start - 1] != lf, units[start - 1] != cr { start -= 1 }
        var end = min(range.upperBound, units.count)
        while end < units.count, units[end] != lf, units[end] != cr { end += 1 }
        if end < units.count {
            end += units[end] == cr && end + 1 < units.count && units[end + 1] == lf ? 2 : 1
        }
        return start..<end
    }

    private func assertWellFormed(_ ranges: [Range<Int>], length: Int, sourceLocation: SourceLocation = #_sourceLocation) {
        for (index, range) in ranges.enumerated() {
            #expect(!range.isEmpty && range.lowerBound >= 0 && range.upperBound <= length, sourceLocation: sourceLocation)
            if index > 0 {
                #expect(ranges[index - 1].upperBound < range.lowerBound, sourceLocation: sourceLocation)
            }
        }
    }
}

private extension IndexSet {
    init(ranges: [Range<Int>]) {
        self.init()
        for range in ranges { insert(integersIn: range) }
    }
}
