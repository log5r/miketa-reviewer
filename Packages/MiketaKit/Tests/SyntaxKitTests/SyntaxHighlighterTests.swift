import Foundation
@testable import SyntaxKit
import Synchronization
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
    ///
    /// パースを区切らないパーサで比べる（LanguageHighlightTests の同名のテストと同じ理由。設計書 8.3）。
    @Test(arguments: [LanguageID.swift, .json])
    func incrementalParseMatchesFullParse(language: LanguageID) async throws {
        let highlighter = SyntaxHighlighter(parseSlice: 0)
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

    /// 大きな文書のパースとクエリが、途中まで進んだところでキャンセルされると、次に確かめる箇所で止まる。
    ///
    /// 時間で待ってからキャンセルすると、遅い機械では待つ間に処理が終わってしまう。キャンセルを確かめる箇所の
    /// フックで、処理が途中まで進んだことを確かめてからキャンセルする。
    @Test func cancelsLongParseAndQuery() async throws {
        let text = String(repeating: Self.swiftSource + "\n", count: 8_000)  // 約 10 万行
        // 2 回目の確かめでキャンセルする。パースは区切りを 1 つ進めて、まだ終わっていないところ（終わっていれば
        // 2 回目の確かめに来ない）。クエリは結果を `matchesPerCancellationCheck` の 2 倍まで読んだところ
        let cancelAt = 2

        let parseCheckpoints = CheckpointCounter(cancelAt: cancelAt)
        let parsing = SyntaxHighlighter(cancellationCheckpoint: parseCheckpoints.reach)
        let parseTask = Task { try await parsing.parse(text, language: .swift) }
        await #expect(throws: CancellationError.self) { try await parseTask.value }
        #expect(parseCheckpoints.count == cancelAt)  // キャンセルの後は区切りを進めていない

        let tree = try await highlighter.parse(text, language: .swift)
        let queryCheckpoints = CheckpointCounter(cancelAt: cancelAt)
        let querying = SyntaxHighlighter(cancellationCheckpoint: queryCheckpoints.reach)
        let queryTask = Task { try await querying.highlights(tree, in: 0..<tree.utf16Length) }
        await #expect(throws: CancellationError.self) { try await queryTask.value }
        #expect(queryCheckpoints.count == cancelAt)  // キャンセルの後は結果を読み進めていない

        // キャンセルしなければ、クエリはもっと先まで進む（途中で止まっていた）
        let fullCheckpoints = CheckpointCounter(cancelAt: nil)
        let full = SyntaxHighlighter(cancellationCheckpoint: fullCheckpoints.reach)
        _ = try await full.highlights(tree, in: 0..<tree.utf16Length)
        #expect(fullCheckpoints.count > cancelAt)
    }

    // MARK: - 補助（HighlightTestSupport）

    private func range(of substring: String, in text: String) -> Range<Int>? {
        HighlightTestSupport.range(of: substring, in: text)
    }

    private func run(containing substring: String, in text: String, runs: [HighlightRun]) -> HighlightRun? {
        HighlightTestSupport.run(containing: substring, in: text, runs: runs)
    }

    private func kind(of substring: String, in text: String, runs: [HighlightRun],
                      sourceLocation: SourceLocation = #_sourceLocation) -> TokenKind? {
        HighlightTestSupport.kind(of: substring, in: text, runs: runs, sourceLocation: sourceLocation)
    }

    private func assertWellFormed(_ runs: [HighlightRun], in range: Range<Int>,
                                  sourceLocation: SourceLocation = #_sourceLocation) {
        HighlightTestSupport.assertWellFormed(runs, in: range, sourceLocation: sourceLocation)
    }

    private func clip(_ runs: [HighlightRun], to range: Range<Int>) -> [HighlightRun] {
        HighlightTestSupport.clip(runs, to: range)
    }

    private func characterBoundaries(of text: String) -> [Int] {
        HighlightTestSupport.characterBoundaries(of: text)
    }
}

/// キャンセルを確かめる箇所に来た回数を数え、`cancelAt` 回目でそのときの Task をキャンセルする
final class CheckpointCounter: Sendable {
    private let reached = Atomic<Int>(0)
    private let cancelAt: Int?

    init(cancelAt: Int?) {
        self.cancelAt = cancelAt
    }

    var count: Int { reached.load(ordering: .relaxed) }

    @Sendable func reach() {
        let count = reached.add(1, ordering: .relaxed).newValue
        if count == cancelAt {
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
}
