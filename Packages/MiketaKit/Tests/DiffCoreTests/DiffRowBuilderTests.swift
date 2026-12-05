import DiffCore
import Testing

/// 行モデルの組み立てのテスト（設計書 8.2、仕様 DF-01、DF-04、DF-05、DF-06、T29）
struct DiffRowBuilderTests {
    /// 「l0」〜「l9」の 10 行
    static let tenLines = (0..<10).map { "l\($0)\n" }

    private func fileDiff(_ old: [String], _ new: [String]) async throws -> FileDiff {
        let oldText = DiffText(lines: old), newText = DiffText(lines: new)
        return FileDiff(old: oldText, new: newText, lines: try await LineDiffer.diff(from: oldText, to: newText))
    }

    private func rows(
        _ diff: FileDiff, _ layout: DiffLayout, context: Int = 3, expansions: DiffExpansions = DiffExpansions()
    ) -> DiffRows {
        let result = DiffRowBuilder.rows(for: diff, layout: layout, context: context, expansions: expansions)
        checkInvariants(result, diff: diff, layout: layout)
        return result
    }

    // MARK: - 並び

    @Test func inlineRows() async throws {
        // l4 を x と y に置き換える
        var new = Self.tenLines
        new.replaceSubrange(4..<5, with: ["x\n", "y\n"])
        let diff = try await fileDiff(Self.tenLines, new)
        let result = rows(diff, .inline, context: 1)
        let hunk = DiffHunk(old: 3..<6, new: 3..<7, changes: 0..<1, precedingRegion: 0)
        #expect(result.rows == [
            .fileHeader,
            .collapsed(DiffGap(region: 0, old: 0..<3, new: 0..<3)),
            .hunkHeader(hunk),
            .context(old: 3, new: 3),
            .removed(old: 4),
            .added(new: 4),
            .added(new: 5),
            .context(old: 5, new: 6),
            .collapsed(DiffGap(region: 1, old: 6..<10, new: 7..<11)),
        ])
        #expect(result.hunks == [hunk])
        #expect(hunk.header == "@@ -4,3 +4,4 @@")
        #expect(result.changeRows == [4..<7])
    }

    @Test func sideBySideRowsAreAlignedWithFillers() async throws {
        var new = Self.tenLines
        new.replaceSubrange(4..<5, with: ["x\n", "y\n"])
        let diff = try await fileDiff(Self.tenLines, new)
        let result = rows(diff, .sideBySide, context: 1)
        #expect(Array(result.rows[3...6]) == [
            .context(old: 3, new: 3),
            .pair(old: 4, new: 4),
            .pair(old: nil, new: 5),
            .context(old: 5, new: 6),
        ])
        #expect(result.changeRows == [4..<6])
        // 削除が多い側では、新側が詰め行になる
        let reversed = rows(try await fileDiff(new, Self.tenLines), .sideBySide, context: 1)
        #expect(Array(reversed.rows[4...5]) == [.pair(old: 4, new: 4), .pair(old: 5, new: nil)])
    }

    @Test(arguments: [0, 1, 3, 100])
    func foldingFollowsContextLineCount(context: Int) async throws {
        // 1 行目と 9 行目を変える。間の変わらない行は 7 行
        var new = Self.tenLines
        new[1] = "one\n"
        new[9] = "nine\n"
        let diff = try await fileDiff(Self.tenLines, new)
        let result = rows(diff, .inline, context: context)
        let gaps = result.rows.compactMap { row -> DiffGap? in
            if case .collapsed(let gap) = row { gap } else { nil }
        }
        switch context {
        case 0:
            #expect(gaps.map(\.old) == [0..<1, 2..<9])
            #expect(result.hunks.map(\.header) == ["@@ -2 +2 @@", "@@ -10 +10 @@"])
        case 1:
            #expect(gaps.map(\.old) == [3..<8])
            #expect(result.hunks.map(\.header) == ["@@ -1,3 +1,3 @@", "@@ -9,2 +9,2 @@"])
        case 3:
            #expect(gaps.map(\.old) == [5..<6])
            #expect(result.hunks.map(\.header) == ["@@ -1,5 +1,5 @@", "@@ -7,4 +7,4 @@"])
        default:
            // 文脈が重なるので 1 つのハンクにまとまる
            #expect(gaps.isEmpty)
            #expect(result.hunks == [DiffHunk(old: 0..<10, new: 0..<10, changes: 0..<2, precedingRegion: nil)])
        }
    }

    @Test func hunksMergeWhenGapIsTwiceTheContext() async throws {
        // 変更の間が 6 行で文脈が 3 行なら 1 つのハンク、7 行なら 2 つ
        for (between, hunkCount) in [(6, 1), (7, 2)] {
            let old = (0..<(between + 8)).map { "l\($0)\n" }
            var new = old
            new[0] = "first\n"
            new[between + 1] = "second\n"
            let result = rows(try await fileDiff(old, new), .inline, context: 3)
            #expect(result.hunks.count == hunkCount)
        }
    }

    // MARK: - 展開

    @Test func expandingStepByStep() async throws {
        // 30 行の真ん中（15 行目）だけを変える。文脈 3 なら、前に 12 行、後ろに 11 行が隠れる
        let old = (0..<30).map { "l\($0)\n" }
        var new = old
        new[15] = "changed\n"
        let diff = try await fileDiff(old, new)
        var expansions = DiffExpansions()
        func gap(_ region: Int) -> DiffGap? {
            rows(diff, .inline, expansions: expansions).rows.lazy.compactMap { row -> DiffGap? in
                if case .collapsed(let gap) = row, gap.region == region { gap } else { nil }
            }.first
        }
        #expect(gap(0)?.old == 0..<12)
        #expect(gap(1)?.old == 19..<30)

        // 上へ: 隠れた行の末尾から 5 行
        expansions.expand(try #require(gap(0)), .up, step: 5)
        #expect(gap(0)?.old == 0..<7)
        // 下へ: 先頭から 5 行。ファイルの先頭に、変更を含まないハンクができる
        expansions.expand(try #require(gap(0)), .down, step: 5)
        #expect(gap(0)?.old == 5..<7)
        let split = rows(diff, .inline, expansions: expansions)
        #expect(split.hunks.map(\.old) == [0..<5, 7..<19])
        #expect(split.hunks.map(\.changes) == [0..<0, 0..<1])
        #expect(split.hunks.map(\.precedingRegion) == [nil, 0])
        // 隠れた行より多く見せても、隠れた行の分だけになる。2 つのハンクがつながる
        expansions.expand(try #require(gap(0)), .down, step: 100)
        #expect(gap(0) == nil)
        let merged = rows(diff, .inline, expansions: expansions)
        #expect(merged.hunks == [DiffHunk(old: 0..<19, new: 0..<19, changes: 0..<1, precedingRegion: nil)])

        // すべて
        expansions.expand(try #require(gap(1)), .all)
        #expect(gap(1) == nil)
        #expect(rows(diff, .inline, expansions: expansions).rows.count == 1 + 1 + 31)
    }

    @Test func expandingKeepsIdentifiersAndOnlyInsertsLineRows() async throws {
        let old = (0..<60).map { "l\($0)\n" }
        var new = old
        new[10] = "a\n"
        new[40] = "b\n"
        new.insert("c\n", at: 50)
        let diff = try await fileDiff(old, new)
        for layout in DiffLayout.allCases {
            var expansions = DiffExpansions()
            var before = rows(diff, layout, expansions: expansions)
            for direction in [DiffExpansionDirection.up, .down, .up, .down, .up, .all] {
                for _ in 0..<2 {
                    let gaps = before.rows.compactMap { row -> DiffGap? in
                        if case .collapsed(let gap) = row { gap } else { nil }
                    }
                    guard let gap = gaps.first(where: { $0.region == 1 }) ?? gaps.first else { break }
                    expansions.expand(gap, direction, step: 7)
                    let after = rows(diff, layout, expansions: expansions)
                    expectOnlyInsertions(from: before, to: after)
                    before = after
                }
            }
        }
    }

    /// 内容の行は挿入だけで、消えるのは折りたたみの行とハンク見出しの行だけ。残った行の順は保たれる
    private func expectOnlyInsertions(from before: DiffRows, to after: DiffRows) {
        let afterIDs = after.rows.map(\.id)
        let positions = Dictionary(uniqueKeysWithValues: afterIDs.enumerated().map { ($1, $0) })
        var last = -1
        for row in before.rows {
            guard let position = positions[row.id] else {
                switch row {
                case .collapsed, .hunkHeader: continue
                default: Issue.record("内容の行 \(row) が消えた"); continue
                }
            }
            #expect(position > last)
            last = position
        }
        let hiddenBefore = before.rows.reduce(0) { if case .collapsed(let gap) = $1 { $0 + gap.old.count } else { $0 } }
        let hiddenAfter = after.rows.reduce(0) { if case .collapsed(let gap) = $1 { $0 + gap.old.count } else { $0 } }
        #expect(hiddenAfter <= hiddenBefore)
    }

    @Test func expansionsAddToContextLines() async throws {
        let old = (0..<30).map { "l\($0)\n" }
        var new = old
        new[15] = "changed\n"
        let diff = try await fileDiff(old, new)
        var expansions = DiffExpansions()
        expansions.expand(DiffGap(region: 1, old: 19..<30, new: 19..<30), .down, step: 4)
        // 文脈 3 + 見せた 4 行。文脈を 1 にしても、見せた行は変更から続いたまま
        #expect(rows(diff, .inline, context: 3, expansions: expansions).hunks.last?.old == 12..<23)
        #expect(rows(diff, .inline, context: 1, expansions: expansions).hunks.last?.old == 14..<21)
    }

    // MARK: - 特別な場合

    @Test func identicalFilesAreOneFold() async throws {
        let diff = try await fileDiff(Self.tenLines, Self.tenLines)
        let result = rows(diff, .sideBySide)
        let gap = DiffGap(region: 0, old: 0..<10, new: 0..<10)
        #expect(result.rows == [.fileHeader, .collapsed(gap)])
        var expansions = DiffExpansions()
        expansions.expand(gap, .all)
        let expanded = rows(diff, .sideBySide, expansions: expansions)
        #expect(expanded.hunks == [DiffHunk(old: 0..<10, new: 0..<10, changes: 0..<0, precedingRegion: nil)])
        #expect(expanded.changeRows == [])
    }

    @Test func emptyFiles() async throws {
        let both = rows(try await fileDiff([], []), .inline)
        #expect(both.rows == [.fileHeader])
        #expect(both.hunks == [])

        let added = rows(try await fileDiff([], ["a\n", "b\n"]), .inline)
        #expect(added.rows == [
            .fileHeader,
            .hunkHeader(DiffHunk(old: 0..<0, new: 0..<2, changes: 0..<1, precedingRegion: nil)),
            .added(new: 0),
            .added(new: 1),
        ])
        #expect(added.hunks.first?.header == "@@ -0,0 +1,2 @@")

        let removed = rows(try await fileDiff(["a\n"], []), .sideBySide)
        #expect(removed.rows.last == .pair(old: 0, new: nil))
        #expect(removed.hunks.first?.header == "@@ -1 +0,0 @@")
    }

    @Test func hunkHeaderForPureInsertionUsesPrecedingLine() async throws {
        // git と同じく、0 行の側は直前の行の番号を書く
        var new = Self.tenLines
        new.insert("x\n", at: 5)
        let result = rows(try await fileDiff(Self.tenLines, new), .inline, context: 0)
        #expect(result.hunks.first?.header == "@@ -5,0 +6 @@")
    }

    @Test func missingFinalLineBreakIsMarked() async throws {
        // 末尾の改行だけが違う
        let diff = try await fileDiff(["a\n", "b"], ["a\n", "b\n"])
        let result = rows(diff, .inline)
        #expect(result.oldLineWithoutBreak == 1)
        #expect(result.newLineWithoutBreak == nil)
        #expect(result.rows.suffix(2) == [.removed(old: 1), .added(new: 1)])

        let both = rows(try await fileDiff(["a"], ["b"]), .inline)
        #expect(both.oldLineWithoutBreak == 0 && both.newLineWithoutBreak == 0)
        let empty = rows(try await fileDiff([], ["b\n"]), .inline)
        #expect(empty.oldLineWithoutBreak == nil && empty.newLineWithoutBreak == nil)
    }

    @Test func endsWithLineBreak() {
        #expect(DiffText("").endsWithLineBreak)
        #expect(DiffText("a\n").endsWithLineBreak)
        #expect(DiffText("a\r\n").endsWithLineBreak)
        #expect(DiffText("a\r").endsWithLineBreak)
        #expect(!DiffText("a\nb").endsWithLineBreak)
        func utf16(_ string: String, littleEndian: Bool = true) -> DiffText {
            DiffText(bytes: string.utf16.flatMap {
                littleEndian ? [UInt8($0 & 0xFF), UInt8($0 >> 8)] : [UInt8($0 >> 8), UInt8($0 & 0xFF)]
            }, unit: littleEndian ? .utf16LittleEndian : .utf16BigEndian)
        }
        #expect(utf16("a\n").endsWithLineBreak)
        #expect(utf16("a\r\n", littleEndian: false).endsWithLineBreak)
        #expect(!utf16("a\nb").endsWithLineBreak)
        // 「ਊ」（U+0A0A）の下位バイトは改行と同じ値だが、改行ではない
        #expect(!utf16("\u{0A0A}").endsWithLineBreak)
        #expect(!DiffText(bytes: [0x61, 0x00, 0x0A], unit: .utf16LittleEndian).endsWithLineBreak)
    }

    @Test func timedOutDiffIsOneHunk() {
        let old = DiffText(lines: Self.tenLines), new = DiffText(lines: ["x\n"])
        let diff = FileDiff(old: old, new: new, lines: LineDiff(
            changes: [LineChange(old: 0..<10, new: 0..<1)], approximation: .timedOut))
        let result = rows(diff, .sideBySide)
        #expect(result.hunks.map(\.header) == ["@@ -1,10 +1 @@"])
        #expect(result.changeRows == [2..<12])
    }

    // MARK: - 性質

    @Test func randomDiffsKeepInvariants() async throws {
        var random = SeededRandomNumberGenerator(seed: 29)
        let vocabulary = ["a\n", "b\n", "c\n", "}\n", "\n", "d"]
        for _ in 0..<200 {
            let old = (0..<Int.random(in: 0...40, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }
            var new = old
            for _ in 0..<Int.random(in: 0...5, using: &random) {
                let position = Int.random(in: 0...new.count, using: &random)
                if Bool.random(using: &random) || new.isEmpty {
                    new.insert(vocabulary.randomElement(using: &random)!, at: position)
                } else {
                    new.remove(at: min(position, new.count - 1))
                }
            }
            // 改行のない「d」は、最後の行でだけそのまま残す
            func terminated(_ lines: [String]) -> [String] {
                lines.enumerated().map { $0.offset < lines.count - 1 && $0.element == "d" ? "d\n" : $0.element }
            }
            let diff = try await fileDiff(terminated(old), terminated(new))
            let context = Int.random(in: 0...4, using: &random)
            for layout in DiffLayout.allCases {
                var expansions = DiffExpansions()
                for _ in 0..<4 {
                    let result = rows(diff, layout, context: context, expansions: expansions)
                    let gaps = result.rows.compactMap { row -> DiffGap? in
                        if case .collapsed(let gap) = row { gap } else { nil }
                    }
                    guard let gap = gaps.randomElement(using: &random) else { break }
                    expansions.expand(gap, DiffExpansionDirection.allCases.randomElement(using: &random)!,
                                      step: Int.random(in: 1...6, using: &random))
                    expectOnlyInsertions(from: result, to: rows(diff, layout, context: context, expansions: expansions))
                }
            }
        }
    }

    /// どの組み立てでも成り立つこと
    private func checkInvariants(_ result: DiffRows, diff: FileDiff, layout: DiffLayout) {
        #expect(result.rows.first == .fileHeader)
        #expect(Set(result.rows.map(\.id)).count == result.rows.count, "識別子が重複している")

        // 両側の行が、表示する行と隠れた行で、ちょうど 1 回ずつ順に現れる
        var nextOld = 0, nextNew = 0
        var currentHunk: DiffHunk?
        var hunkOld: [Int] = [], hunkNew: [Int] = []
        var hunks: [DiffHunk] = []
        func finishHunk() {
            guard let hunk = currentHunk else { return }
            #expect(hunkOld == Array(hunk.old), "ハンクの旧側の範囲 \(hunk.old)")
            #expect(hunkNew == Array(hunk.new), "ハンクの新側の範囲 \(hunk.new)")
            hunks.append(hunk)
            currentHunk = nil
        }
        func see(old: Int?, new: Int?) {
            if let old {
                #expect(old == nextOld)
                nextOld += 1
                hunkOld.append(old)
            }
            if let new {
                #expect(new == nextNew)
                nextNew += 1
                hunkNew.append(new)
            }
            #expect(currentHunk != nil, "ハンクの外の行")
        }
        for row in result.rows {
            switch row {
            case .fileHeader: break
            case .comment:
                Issue.record("組み立てた行にコメントの行はない")
            case .collapsed(let gap):
                finishHunk()
                #expect(!gap.old.isEmpty && gap.old.count == gap.new.count)
                #expect(gap.old.lowerBound == nextOld && gap.new.lowerBound == nextNew)
                nextOld = gap.old.upperBound
                nextNew = gap.new.upperBound
            case .hunkHeader(let hunk):
                finishHunk()
                currentHunk = hunk
                hunkOld = []
                hunkNew = []
            case .context(let old, let new):
                see(old: old, new: new)
            case .removed(let old):
                #expect(layout == .inline)
                see(old: old, new: nil)
            case .added(let new):
                #expect(layout == .inline)
                see(old: nil, new: new)
            case .pair(let old, let new):
                #expect(layout == .sideBySide)
                #expect(old != nil || new != nil)
                see(old: old, new: new)
            }
        }
        finishHunk()
        #expect(nextOld == diff.old.lineCount)
        #expect(nextNew == diff.new.lineCount)
        #expect(hunks == result.hunks)

        // 変更の行の範囲は、変更と同じ数の変更の行を指す
        #expect(result.changeRows.count == diff.lines.changes.count)
        for (change, range) in zip(diff.lines.changes, result.changeRows) {
            let expected = layout == .inline
                ? change.old.count + change.new.count : max(change.old.count, change.new.count)
            #expect(range.count == expected)
            for row in result.rows[range] {
                switch row {
                case .removed, .added, .pair: break
                default: Issue.record("変更の範囲に \(row)")
                }
            }
        }
    }
}
