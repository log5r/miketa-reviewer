import Foundation
@testable import SyntaxKit
import Testing

struct SyntaxHighlighterTests {
    private let highlighter = SyntaxHighlighter()

    // MARK: - 固定例

    private static let swiftSource = """
        import Foundation

        /// Greets someone.
        @MainActor
        func greet(name: String) -> Int {
            // count
            let count = 42 + 1.5
            if self.isEnabled, name == "hi\\n" {
                print(true, nil)
            }
            return count
        }
        """

    @Test func highlightsSwiftTokens() async throws {
        let text = Self.swiftSource
        let tree = try await highlighter.parse(text, language: .swift)
        let runs = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)

        #expect(kind(of: "import", in: text, runs: runs) == .keyword)
        #expect(kind(of: "/// Greets someone.", in: text, runs: runs) == .documentationComment)
        #expect(kind(of: "// count", in: text, runs: runs) == .comment)
        #expect(kind(of: "@", in: text, runs: runs) == .attribute)
        #expect(kind(of: "func", in: text, runs: runs) == .keyword)
        #expect(kind(of: "greet", in: text, runs: runs) == .function)
        #expect(kind(of: "String", in: text, runs: runs) == .type)
        #expect(kind(of: "42", in: text, runs: runs) == .number)
        #expect(kind(of: "1.5", in: text, runs: runs) == .number)
        #expect(kind(of: "self", in: text, runs: runs) == .builtinVariable)
        #expect(kind(of: "isEnabled", in: text, runs: runs) == .property)
        #expect(kind(of: "hi", in: text, runs: runs) == .string)
        #expect(kind(of: "\\n", in: text, runs: runs) == .stringEscape)
        #expect(kind(of: "true", in: text, runs: runs) == .constant)
        #expect(kind(of: "nil", in: text, runs: runs) == .constant)
        #expect(kind(of: "return", in: text, runs: runs) == .keyword)
        // 後に書いたパターンが勝つ（tree-sitter-swift は nvim の流儀）: print は変数ではなく関数
        #expect(kind(of: "print", in: text, runs: runs) == .function)
        assertWellFormed(runs, in: 0..<tree.utf16Length)
    }

    @Test func highlightsJSONTokens() async throws {
        let text = #"{"name": "miketa", "count": 3, "ok": true, "none": null, "esc": "a\tb"}"#
        let tree = try await highlighter.parse(text, language: .json)
        let runs = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)

        // 先に書いたパターンが勝つ（tree-sitter-json は tree-sitter の流儀）: キーは文字列ではなくキー
        #expect(kind(of: #""name""#, in: text, runs: runs) == .property)
        #expect(kind(of: #""miketa""#, in: text, runs: runs) == .string)
        #expect(kind(of: "3", in: text, runs: runs) == .number)
        #expect(kind(of: "true", in: text, runs: runs) == .constant)
        #expect(kind(of: "null", in: text, runs: runs) == .constant)
        #expect(kind(of: #"\t"#, in: text, runs: runs) == .stringEscape)
        #expect(kind(of: "{", in: text, runs: runs) == nil)
        assertWellFormed(runs, in: 0..<tree.utf16Length)
    }

    /// 位置は UTF-16 単位。サロゲートペア、結合文字、日本語、CRLF の後ろでもずれない。
    @Test func usesUTF16Offsets() async throws {
        let text = "let 名前 = \"😀e\u{301}\"\r\n// コメント 👍🏽\r\nlet n = 1 // 末尾"
        let tree = try await highlighter.parse(text, language: .swift)
        let runs = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)

        #expect(run(containing: "😀e\u{301}", in: text, runs: runs) == HighlightRun(range: 9..<15, kind: .string))
        // tree-sitter-swift の行コメントは LF の手前まで（CRLF の CR を含む）
        #expect(run(containing: "// コメント 👍🏽", in: text, runs: runs) == HighlightRun(range: 17..<30, kind: .comment))
        #expect(range(of: "// コメント 👍🏽\r", in: text) == 17..<30)
        #expect(kind(of: "1", in: text, runs: runs) == .number)
        #expect(run(containing: "// 末尾", in: text, runs: runs)?.range == range(of: "// 末尾", in: text))
        #expect(runs.last?.range.upperBound == (text as NSString).length)
    }

    // MARK: - 範囲を指定したクエリ

    /// 範囲を指定した結果は範囲の外を含まず、全体の結果をその範囲に切り詰めたものと一致する。
    @Test func rangeQueryStaysInsideRange() async throws {
        let text = Self.swiftSource
        let tree = try await highlighter.parse(text, language: .swift)
        let all = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)

        var generator = SeededGenerator(seed: 7)
        for _ in 0..<200 {
            let start = Int.random(in: 0...tree.utf16Length, using: &generator)
            let end = Int.random(in: start...tree.utf16Length, using: &generator)
            let runs = try await highlighter.highlights(tree, in: start..<end)
            assertWellFormed(runs, in: start..<end)
            #expect(runs == clip(all, to: start..<end))
        }
        // 文書の外にはみ出した範囲は切り詰める
        #expect(try await highlighter.highlights(tree, in: tree.utf16Length..<(tree.utf16Length + 10)).isEmpty)
        let tail = try await highlighter.highlights(tree, in: (tree.utf16Length - 5)..<(tree.utf16Length + 10))
        assertWellFormed(tail, in: (tree.utf16Length - 5)..<tree.utf16Length)
    }

    // MARK: - 増分パース

    /// 編集を重ねた増分パースの結果が、編集後の文書を全体からパースした結果と一致する。
    @Test(arguments: [LanguageID.swift, .json])
    func incrementalParseMatchesFullParse(language: LanguageID) async throws {
        let pieces: [String] = language == .swift
            ? ["let ", "x", " = ", "\"😀\"", "\r\n", "\n", "func f() {", "}", "// あ", "1", "(", ")", "e\u{301}", "."]
            : ["{", "}", "[", "]", "\"k😀\"", ": ", "1", ", ", "\r\n", "\n", "true", "\"あ\""]
        var generator = SeededGenerator(seed: language == .swift ? 1 : 2)
        var text = language == .swift ? Self.swiftSource : #"{"a": [1, 2, {"b": "c"}], "d": null}"#
        var tree = try await highlighter.parse(text, language: language)

        for _ in 0..<60 {
            var units = Array(text.utf16)
            // サロゲートペアを分けないよう、文字の境界で編集する
            let boundaries = characterBoundaries(of: text)
            let start = boundaries.randomElement(using: &generator)!
            let end = boundaries.filter { $0 >= start }.randomElement(using: &generator)!
            let replacement = (0..<Int.random(in: 0...2, using: &generator))
                .map { _ in pieces.randomElement(using: &generator)! }.joined()
            units.replaceSubrange(start..<end, with: Array(replacement.utf16))
            let newText = String(decoding: units, as: UTF16.self)
            let edit = TextEdit(range: start..<end, replacementLength: replacement.utf16.count)

            tree = try await highlighter.reparse(tree, edit: edit, newText: newText)
            text = newText
            let full = try await highlighter.parse(text, language: language)
            #expect(tree.sExpression == full.sExpression)
            let incrementalRuns = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)
            let fullRuns = try await highlighter.highlights(full, in: 0..<full.utf16Length)
            #expect(incrementalRuns == fullRuns)
        }
    }

    @Test func rejectsEditThatDoesNotMatchText() async throws {
        let tree = try await highlighter.parse("let a = 1", language: .swift)
        await #expect(throws: SyntaxError.editOutOfBounds) {
            try await highlighter.reparse(tree, edit: TextEdit(range: 8..<20, replacementLength: 1), newText: "let a = 2")
        }
        await #expect(throws: SyntaxError.editOutOfBounds) {
            try await highlighter.reparse(tree, edit: TextEdit(range: 8..<9, replacementLength: 1), newText: "let a = 22")
        }
    }

    @Test func throwsForUnsupportedLanguage() async {
        await #expect(throws: SyntaxError.unsupportedLanguage(LanguageID(rawValue: "cobol"))) {
            try await highlighter.parse("", language: LanguageID(rawValue: "cobol"))
        }
    }

    @Test func handlesEmptyText() async throws {
        let tree = try await highlighter.parse("", language: .swift)
        #expect(tree.utf16Length == 0)
        #expect(try await highlighter.highlights(tree, in: 0..<0).isEmpty)
    }

    // MARK: - キャンセル

    @Test func cancelledTaskDoesNotParse() async throws {
        let highlighter = highlighter
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await highlighter.parse(Self.swiftSource, language: .swift)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// 大きな文書のパースとクエリが、途中でキャンセルされて止まる。
    @Test func cancelsLongParseAndQuery() async throws {
        let highlighter = highlighter
        let text = String(repeating: Self.swiftSource + "\n", count: 8_000)  // 約 10 万行

        let clock = ContinuousClock()
        let parseStart = clock.now
        let parseTask = Task { try await highlighter.parse(text, language: .swift) }
        try await Task.sleep(for: .milliseconds(20))
        parseTask.cancel()
        await #expect(throws: CancellationError.self) { try await parseTask.value }
        let parseElapsed = clock.now - parseStart

        let tree = try await highlighter.parse(text, language: .swift)
        let queryStart = clock.now
        let queryTask = Task { try await highlighter.highlights(tree, in: 0..<tree.utf16Length) }
        try await Task.sleep(for: .milliseconds(20))
        queryTask.cancel()
        await #expect(throws: CancellationError.self) { try await queryTask.value }
        let queryElapsed = clock.now - queryStart

        // 最後まで進めずに止まっている（全体の処理は数百ミリ秒〜数秒かかる）
        let fullStart = clock.now
        _ = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)
        let fullQuery = clock.now - fullStart
        #expect(queryElapsed < fullQuery)
        #expect(parseElapsed < .seconds(5))
    }

    // MARK: - 補助

    private func range(of substring: String, in text: String) -> Range<Int>? {
        let found = (text as NSString).range(of: substring)
        return found.location == NSNotFound ? nil : found.location..<(found.location + found.length)
    }

    private func run(containing substring: String, in text: String, runs: [HighlightRun]) -> HighlightRun? {
        guard let target = range(of: substring, in: text) else { return nil }
        return runs.first { $0.range.contains(target.lowerBound) }
    }

    /// `substring`（最初に現れたもの）の全体が 1 つの種別で塗られていれば、その種別
    private func kind(of substring: String, in text: String, runs: [HighlightRun]) -> TokenKind? {
        guard let target = range(of: substring, in: text) else {
            Issue.record("\(substring) not found")
            return nil
        }
        let covering = runs.filter { $0.range.overlaps(target) }
        guard let first = covering.first, covering.allSatisfy({ $0.kind == first.kind }),
              covering.first!.range.lowerBound <= target.lowerBound,
              covering.last!.range.upperBound >= target.upperBound
        else { return nil }
        return first.kind
    }

    private func assertWellFormed(_ runs: [HighlightRun], in range: Range<Int>,
                                  sourceLocation: SourceLocation = #_sourceLocation) {
        for run in runs {
            #expect(!run.range.isEmpty, sourceLocation: sourceLocation)
            #expect(range.lowerBound <= run.range.lowerBound && run.range.upperBound <= range.upperBound,
                    sourceLocation: sourceLocation)
        }
        for (previous, next) in zip(runs, runs.dropFirst()) {
            #expect(previous.range.upperBound <= next.range.lowerBound, sourceLocation: sourceLocation)
            if previous.range.upperBound == next.range.lowerBound {
                #expect(previous.kind != next.kind, sourceLocation: sourceLocation)
            }
        }
    }

    private func clip(_ runs: [HighlightRun], to range: Range<Int>) -> [HighlightRun] {
        runs.compactMap { run in
            let clipped = run.range.clamped(to: range)
            return clipped.isEmpty ? nil : HighlightRun(range: clipped, kind: run.kind)
        }
    }

    private func characterBoundaries(of text: String) -> [Int] {
        var boundaries = [0]
        var offset = 0
        for character in text {
            offset += character.utf16.count
            boundaries.append(offset)
        }
        return boundaries
    }
}
