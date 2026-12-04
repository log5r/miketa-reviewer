import AppKit
import DiffCore
import SyntaxKit
import Testing
@testable import MiketaReviewer

/// 差分の行の飾り（T44。設計書 8.2 の「行の飾り」。仕様 DF-02、DF-03）
@MainActor
struct DiffDecorationsTests {
    private static let style = EditorTextStyle(font: .monospacedSystemFont(ofSize: 12, weight: .regular), tabWidth: 4)

    private static func text(_ lines: [String]) -> String {
        lines.map { $0 + "\n" }.joined()
    }

    /// Swift の 200 行。100 行目だけを変える
    private static func swiftContent() async throws -> DiffViewContent {
        let old = (0..<200).map { "let value\($0) = \($0)" }
        var new = old
        new[100] = "let renamed100 = 100"
        return try await DiffViewContent.make(title: "a.swift", old: text(old), new: text(new))
    }

    /// 300 行の中の 3 行（10、150、290 行目）を少し変えた差分。変更ブロックが 3 つできる
    private static func threeBlocks() async throws -> DiffViewContent {
        let old = (0..<300).map { "line number \($0) of the file" }
        var new = old
        for line in [10, 150, 290] {
            new[line] = "line number \(line) of the edited file"
        }
        return try await DiffViewContent.make(title: "a.txt", old: text(old), new: text(new))
    }

    /// 行内差分の呼び出しを記録する
    private actor InlineCalls {
        private(set) var calls: [[String]] = []
        private(set) var options: [InlineDiffOptions] = []
        func record(_ old: [String], _ options: InlineDiffOptions) {
            calls.append(old)
            self.options.append(options)
        }
    }

    private static func recordingDiffer(_ calls: InlineCalls) -> DiffDecorations.InlineDiffing {
        { old, new, options in
            await calls.record(old, options)
            return try await InlineDiffer.diff(old: old, new: new, options: options)
        }
    }

    // MARK: - ハイライトの範囲から行への対応

    /// つないだ文字列での区間を行の中の位置に直す。行をまたぐ区間は行ごとに切り、改行にかかる部分は捨てる
    @Test func runsAreSplitIntoLines() {
        // "/* a\nb */\nx"
        let starts = [0, 5, 10]
        let lengths = [4, 4, 1]
        let runs = [
            HighlightRun(range: 0..<9, kind: .comment),
            HighlightRun(range: 4..<5, kind: .punctuation),   // 改行だけ
            HighlightRun(range: 10..<11, kind: .variable),
        ]

        let all = DiffDecorations.splitRuns(runs, lineStarts: starts, lineLengths: lengths, lines: 0..<3)
        #expect(all[0] == [HighlightRun(range: 0..<4, kind: .comment)])
        #expect(all[1] == [HighlightRun(range: 0..<4, kind: .comment)])
        #expect(all[2] == [HighlightRun(range: 0..<1, kind: .variable)])

        // 求めた行の外は返さない
        let some = DiffDecorations.splitRuns(runs, lineStarts: starts, lineLengths: lengths, lines: 1..<2)
        #expect(Set(some.keys) == [1])
        #expect(some[1] == [HighlightRun(range: 0..<4, kind: .comment)])
    }

    /// 表の見えている行から行番号の範囲を求める。詰め行の側と見出しは数えない
    @Test func visibleLinesSkipFillers() {
        let rows: [DiffRow] = [.fileHeader, .pair(old: 3, new: nil), .pair(old: nil, new: 7), .context(old: 4, new: 8), .added(new: 9)]
        let lines = DiffDecorations.visibleLines(of: rows)
        #expect(lines.old == IndexSet(integersIn: 3..<5))
        #expect(lines.new == IndexSet(integersIn: 7..<10))

        let none = DiffDecorations.visibleLines(of: [DiffRow.fileHeader])
        #expect(none.old.isEmpty)
        #expect(none.new.isEmpty)
    }

    /// 折りたたみをはさむ 2 つのハンクが見えていても、隠れた行は含めない
    @Test func visibleLinesKeepCollapsedGapsOut() async throws {
        let old = (0..<1000).map { "line \($0)" }
        var new = old
        new[5] = "changed 5"
        new[995] = "changed 995"
        let content = try await DiffViewContent.make(title: "a.txt", old: Self.text(old), new: Self.text(new))
        let rows = DiffRowBuilder.rows(for: content.diff, layout: .sideBySide, context: 3).rows

        let lines = DiffDecorations.visibleLines(of: rows)
        #expect(lines.new == IndexSet(integersIn: 2..<9).union(IndexSet(integersIn: 992..<999)))
        #expect(lines.old == lines.new)
    }

    /// 離れた行の塊はそれぞれにクエリをかけ、間の行は求めない
    @Test func disjointVisibleLinesAreQueriedSeparately() async throws {
        let content = try await Self.swiftContent()
        let highlighter = RecordingHighlighter()
        let decorations = DiffDecorations(content: content, language: .swift, highlighter: highlighter)
        let visible = IndexSet(integersIn: 2..<5).union(IndexSet(integersIn: 190..<193))
        decorations.requestVisible(old: IndexSet(), new: visible)
        await decorations.waitUntilIdle()

        #expect(decorations.highlightedLines(.new) == visible)
        #expect(await highlighter.queries.count == 2)
        #expect(decorations.highlights(.new, line: 100).isEmpty)
        #expect(decorations.highlights(.new, line: 191).contains { $0.kind == .keyword })
    }

    /// 巨大な側はパースしない
    @Test func largeSidesAreNotHighlighted() {
        #expect(DiffDecorations.highlightsSide(lineCount: 10, utf16Length: 100))
        #expect(!DiffDecorations.highlightsSide(lineCount: 0, utf16Length: 0))
        #expect(!DiffDecorations.highlightsSide(lineCount: 100_001, utf16Length: 100))
        #expect(!DiffDecorations.highlightsSide(lineCount: 10, utf16Length: 4 * 1024 * 1024 + 1))
    }

    // MARK: - シンタックスハイライト（DF-03）

    /// 見えている行のうち、まだ求めていない行だけにクエリをかける。スクロールすると足りない行だけを求める
    @Test func onlyVisibleLinesAreHighlighted() async throws {
        let content = try await Self.swiftContent()
        let highlighter = RecordingHighlighter()
        let decorations = DiffDecorations(content: content, language: .swift, highlighter: highlighter)
        decorations.requestVisible(old: nil, new: 50..<60)
        await decorations.waitUntilIdle()

        #expect(decorations.highlightedLines(.new) == IndexSet(integersIn: 50..<60))
        #expect(decorations.highlightedLines(.old).isEmpty)
        let keyword = decorations.highlights(.new, line: 55).first { $0.kind == .keyword }
        #expect(keyword?.range == 0..<3)
        #expect(decorations.highlights(.new, line: 10).isEmpty)

        let lineStart = { (line: Int) in content.newLines[..<line].reduce(0) { $0 + $1.utf16.count + 1 } }
        #expect(await highlighter.queries.map(\.lowerBound) == [lineStart(50)])

        decorations.requestVisible(old: nil, new: 55..<70)
        await decorations.waitUntilIdle()
        #expect(await highlighter.queries.map(\.lowerBound) == [lineStart(50), lineStart(60)])
        #expect(decorations.highlightedLines(.new) == IndexSet(integersIn: 50..<70))
    }

    /// 言語が分からなければパースしない
    @Test func unknownLanguageIsNotHighlighted() async throws {
        let content = try await Self.swiftContent()
        let highlighter = RecordingHighlighter()
        let decorations = DiffDecorations(content: content, language: nil, highlighter: highlighter)
        decorations.requestVisible(old: 0..<10, new: 0..<10)
        await decorations.waitUntilIdle()

        #expect(await highlighter.parseCount == 0)
        #expect(decorations.highlights(.new, line: 0).isEmpty)
    }

    // MARK: - 行内差分（DF-02）

    /// 見えている行を含むブロックだけを求める
    @Test func onlyVisibleBlocksAreDiffed() async throws {
        let content = try await Self.threeBlocks()
        let calls = InlineCalls()
        let decorations = DiffDecorations(content: content, language: nil, inlineDiffer: Self.recordingDiffer(calls))
        #expect(decorations.blocks.count == 3)

        decorations.requestVisible(old: 140..<160, new: 140..<160)
        await decorations.waitUntilIdle()

        #expect(decorations.computedInlineBlocks == [1])
        #expect(await calls.calls == [["line number 150 of the file"]])
        #expect(decorations.inlineChanges(.new, line: 150) != nil)
        #expect(decorations.inlineChanges(.new, line: 10) == nil)
        #expect(decorations.inlineChanges(.new, line: 149) == nil)
    }

    /// スクロールで見えなくなったブロックの計算は止め、結果を捨てる
    @Test func scrollingCancelsStaleRequests() async throws {
        let content = try await Self.threeBlocks()
        let gate = HighlightGate()
        await gate.close()
        let differ: DiffDecorations.InlineDiffing = { old, new, options in
            await gate.pass()
            try Task.checkCancellation()
            return try await InlineDiffer.diff(old: old, new: new, options: options)
        }
        let decorations = DiffDecorations(content: content, language: nil, inlineDiffer: differ)

        decorations.requestVisible(old: 0..<20, new: 0..<20)
        #expect(decorations.pendingInlineBlocks == [0])
        await waitUntil { await gate.arrivals >= 1 }

        decorations.requestVisible(old: 280..<300, new: 280..<300)
        #expect(decorations.pendingInlineBlocks == [2])
        await gate.open()
        await decorations.waitUntilIdle()
        // 止めた計算が戻っても、結果は入らない
        for _ in 0..<10 { await Task.yield() }

        #expect(decorations.computedInlineBlocks == [2])
        #expect(decorations.inlineChanges(.old, line: 10) == nil)
        #expect(decorations.inlineChanges(.old, line: 290) != nil)
    }

    /// 類似度の低いブロックでは強調を出さない。似た行では変わった箇所を出す
    @Test func dissimilarLinesHaveNoEmphasis() async throws {
        let old = ["let total = price * count", "abc"]
        let new = ["let total = price * amount", "completely different words here"]
        let content = try await DiffViewContent.make(title: "a.txt", old: Self.text(old), new: Self.text(new))
        let decorations = DiffDecorations(content: content, language: nil)

        decorations.requestVisible(old: 0..<2, new: 0..<2)
        await decorations.waitUntilIdle()

        let changed = try #require(decorations.inlineChanges(.new, line: 0))
        #expect(changed == [20..<26])   // "amount"
        #expect(decorations.inlineChanges(.new, line: 1) == nil)
        #expect(decorations.inlineChanges(.old, line: 1) == nil)
    }

    /// 粒度を変えると、保った結果を捨てて求め直す
    @Test func changingGranularityRecomputes() async throws {
        let content = try await Self.threeBlocks()
        let calls = InlineCalls()
        let decorations = DiffDecorations(content: content, language: nil, inlineDiffer: Self.recordingDiffer(calls))
        var notified = IndexSet()
        decorations.onChange = { _, new in notified.formUnion(new) }
        decorations.requestVisible(old: 0..<20, new: 0..<20)
        await decorations.waitUntilIdle()
        notified = []

        decorations.inlineOptions.granularity = .character
        await decorations.waitUntilIdle()

        #expect(await calls.options.map(\.granularity) == [.word, .character])
        #expect(notified.contains(10))
        #expect(decorations.computedInlineBlocks == [0])
    }

    // MARK: - 描き方

    /// ハイライトの色は外観で変わる。行内の強調は行の背景より濃く、「カラーで区別しない」では下線も引く
    @Test func attributedTextFollowsAppearanceAndOptions() throws {
        let context = DiffRenderContext(layout: .sideBySide, style: Self.style, displayOptions: .init(), lineCount: 10)
        let side = DiffLineSide(
            kind: .added, oldNumber: nil, newNumber: 0, text: "let x = 1",
            highlights: [HighlightRun(range: 0..<3, kind: .keyword)], changes: [4..<5]
        )

        let string = context.attributedText(for: side)
        let keyword = try #require(string.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        #expect(try Self.resolve(keyword, isDark: false).rgb != Self.resolve(keyword, isDark: true).rgb)
        let emphasis = try #require(string.attribute(.backgroundColor, at: 4, effectiveRange: nil) as? NSColor)
        #expect(try Self.resolve(emphasis, isDark: false).alpha > DiffPresentation.backgroundAlpha(increasedContrast: false))
        #expect(string.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
        #expect(string.attribute(.underlineStyle, at: 4, effectiveRange: nil) == nil)

        context.displayOptions = .init(increasedContrast: true, differentiateWithoutColor: true)
        let accessible = context.attributedText(for: side)
        let stronger = try #require(accessible.attribute(.backgroundColor, at: 4, effectiveRange: nil) as? NSColor)
        #expect(try Self.resolve(stronger, isDark: false).alpha > Self.resolve(emphasis, isDark: false).alpha)
        #expect(accessible.attribute(.underlineStyle, at: 4, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)
    }

    /// 範囲が本文より長くても落ちない（計算の後に本文が変わった場合など）
    @Test func outOfRangeDecorationsAreClamped() {
        let context = DiffRenderContext(layout: .sideBySide, style: Self.style, displayOptions: .init(), lineCount: 10)
        let side = DiffLineSide(
            kind: .removed, oldNumber: 0, newNumber: nil, text: "ab",
            highlights: [HighlightRun(range: 1..<10, kind: .keyword)], changes: [5..<8, 0..<1]
        )
        let string = context.attributedText(for: side)
        #expect(string.length == 2)
        #expect(string.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
    }

    // MARK: - 差分ビュー

    /// 差分ビューは見えている行の飾りを求め、届いたら行のセルに付ける
    @Test func diffViewShowsDecorationsOfVisibleRows() async throws {
        let content = try await Self.swiftContent()
        let controller = DiffViewController(content: content, context: 3, style: Self.style, language: .swift)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        controller.view.frame = window.contentView?.bounds ?? .zero
        window.contentView?.addSubview(controller.view)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        controller.requestVisibleDecorations()
        await controller.decorations.waitUntilIdle()

        let index = try #require(controller.rows.rows.firstIndex { if case .pair(_, 100?) = $0 { true } else { false } })
        let (left, right) = controller.sides(of: controller.rows.rows[index])
        #expect(left?.highlights.contains { $0.kind == .keyword } == true)
        #expect(right?.highlights.contains { $0.kind == .keyword } == true)
        #expect(right?.changes == [4..<14])   // "renamed100"

        controller.inlineGranularity = .character
        #expect(controller.decorations.inlineOptions.granularity == .character)
    }

    /// 言語を変えると（名前の変更で拡張子が変わったとき）、飾りを作り直してハイライトし直す
    @Test func changingLanguageRebuildsDecorations() async throws {
        let content = try await Self.swiftContent()
        let controller = DiffViewController(content: content, context: 3, style: Self.style, language: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        controller.view.frame = window.contentView?.bounds ?? .zero
        window.contentView?.addSubview(controller.view)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        await controller.decorations.waitUntilIdle()
        let before = controller.decorations
        #expect(controller.decorations.highlights(.new, line: 100).isEmpty)

        controller.language = .swift
        await controller.decorations.waitUntilIdle()

        #expect(controller.decorations !== before)
        #expect(controller.decorations.highlights(.new, line: 100).contains { $0.kind == .keyword })
    }

    // MARK: - 補助

    private static func resolve(_ color: NSColor, isDark: Bool) throws -> (rgb: UInt32, alpha: CGFloat) {
        let appearance = try #require(NSAppearance(named: isDark ? .darkAqua : .aqua))
        var result: (UInt32, CGFloat)?
        appearance.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB).map { (ColorContrast.rgb($0), $0.alphaComponent) }
        }
        return try #require(result)
    }
}

/// 実際のハイライタに、パースの回数とクエリの範囲の記録を足したもの
private struct RecordingHighlighter: SyntaxHighlighting {
    private actor Log {
        var parses = 0
        var queries: [Range<Int>] = []
        func parsed() { parses += 1 }
        func queried(_ range: Range<Int>) { queries.append(range) }
    }

    private let base = SyntaxHighlighter()
    private let log = Log()

    var parseCount: Int { get async { await log.parses } }
    var queries: [Range<Int>] { get async { await log.queries } }

    @concurrent func parse(_ text: String, language: LanguageID) async throws -> SyntaxTree {
        await log.parsed()
        return try await base.parse(text, language: language)
    }

    @concurrent func reparse(_ tree: SyntaxTree, edit: TextEdit, newText: String) async throws -> SyntaxTree {
        try await base.reparse(tree, edit: edit, newText: newText)
    }

    @concurrent func highlights(_ tree: SyntaxTree, in range: Range<Int>) async throws -> [HighlightRun] {
        await log.queried(range)
        return try await base.highlights(tree, in: range)
    }
}

/// 条件が満たされるまで譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !(await condition()), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

extension DiffDecorations {
    /// 見えている行を範囲で渡す（テスト用）
    func requestVisible(old: Range<Int>?, new: Range<Int>?) {
        requestVisible(old: old.map { IndexSet(integersIn: $0) } ?? IndexSet(), new: new.map { IndexSet(integersIn: $0) } ?? IndexSet())
    }
}
