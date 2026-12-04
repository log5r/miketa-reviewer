import DiffCore
import Foundation
import Testing

/// 差分の移動、選択、コピー、検索の文字列（T45。設計書 8.2 の「移動、選択、コピー、検索」。仕様 DF-06）
struct DiffNavigationTests {
    static let oldLines = ["alpha", "beta", "gamma"]
    static let newLines = ["alpha", "BETA", "gamma", "delta"]

    private func fileDiff(_ old: [String], _ new: [String]) async throws -> FileDiff {
        let oldText = DiffText(lines: old.map { $0 + "\n" }), newText = DiffText(lines: new.map { $0 + "\n" })
        return FileDiff(old: oldText, new: newText, lines: try await LineDiffer.diff(from: oldText, to: newText))
    }

    private func rows(_ layout: DiffLayout) async throws -> [DiffRow] {
        let diff = try await fileDiff(Self.oldLines, Self.newLines)
        return DiffRowBuilder.rows(for: diff, layout: layout, context: 3).rows
    }

    private func index(of row: DiffRow, in rows: [DiffRow]) throws -> Int {
        try #require(rows.firstIndex(of: row))
    }

    // MARK: - 列の行

    /// 並列は左が旧側、右が新側（詰め行は nil）。インラインは本文の列だけで、文脈の行は新側。見出しは nil
    @Test func lineInColumn() {
        let pair = DiffRow.pair(old: nil, new: 3)
        #expect(pair.line(in: .left, layout: .sideBySide) == nil)
        #expect(pair.line(in: .right, layout: .sideBySide) == DiffLineReference(side: .new, line: 3))
        let context = DiffRow.context(old: 2, new: 5)
        #expect(context.line(in: .left, layout: .sideBySide) == DiffLineReference(side: .old, line: 2))
        #expect(context.line(in: .right, layout: .sideBySide) == DiffLineReference(side: .new, line: 5))
        #expect(context.line(in: .left, layout: .inline) == DiffLineReference(side: .new, line: 5))
        #expect(context.line(in: .right, layout: .inline) == nil)
        #expect(DiffRow.removed(old: 1).line(in: .left, layout: .inline) == DiffLineReference(side: .old, line: 1))
        #expect(DiffRow.fileHeader.line(in: .left, layout: .inline) == nil)
    }

    // MARK: - 次・前の変更

    @Test func changeNavigationFromPositions() {
        let changes = [3..<5, 10..<12, 20..<21]
        // 基準がなければ、次は最初、前は最後
        #expect(DiffChangeNavigation.target(in: changes, direction: .next, from: nil) == 0)
        #expect(DiffChangeNavigation.target(in: changes, direction: .previous, from: nil) == 2)
        // 変更を選んでいる
        #expect(DiffChangeNavigation.target(in: changes, direction: .next, from: 3..<5) == 1)
        #expect(DiffChangeNavigation.target(in: changes, direction: .previous, from: 10..<12) == 0)
        // 最初の変更の前と、最後の変更の後はファイルの端
        #expect(DiffChangeNavigation.target(in: changes, direction: .previous, from: 3..<5) == nil)
        #expect(DiffChangeNavigation.target(in: changes, direction: .next, from: 20..<21) == nil)
        #expect(DiffChangeNavigation.target(in: changes, direction: .next, from: 25..<26) == nil)
        // 見えている先頭の行（空の範囲）。その行で始まる変更は次に数える
        #expect(DiffChangeNavigation.target(in: changes, direction: .next, from: 10..<10) == 1)
        #expect(DiffChangeNavigation.target(in: changes, direction: .previous, from: 10..<10) == 0)
        // 変更の途中から前へは、その変更の先頭
        #expect(DiffChangeNavigation.target(in: changes, direction: .previous, from: 11..<12) == 1)
        // 変更がない
        #expect(DiffChangeNavigation.target(in: [], direction: .next, from: nil) == nil)
    }

    /// 折りたたみの行を基準にすると、その前後の変更へ移る
    @Test func changeNavigationAcrossCollapsedRows() async throws {
        var new = (0..<40).map { "l\($0)" }
        let old = new
        new[2] = "x"
        new[30] = "y"
        let diff = try await fileDiff(old, new)
        let result = DiffRowBuilder.rows(for: diff, layout: .sideBySide, context: 3)
        let collapsed = try #require(result.rows.indices.first { index in
            if case .collapsed(let gap) = result.rows[index] { gap.region == 1 } else { false }
        })
        #expect(result.changeRows.count == 2)
        #expect(DiffChangeNavigation.target(in: result.changeRows, direction: .next, from: collapsed..<(collapsed + 1)) == 1)
        #expect(DiffChangeNavigation.target(in: result.changeRows, direction: .previous, from: collapsed..<(collapsed + 1)) == 0)
    }

    // MARK: - 選択の範囲

    @Test func selectionRangeInRows() {
        let selection = DiffTextSelection(
            column: .left, anchor: DiffTextPosition(row: 3, offset: 1), head: DiffTextPosition(row: 1, offset: 2)
        )
        #expect(selection.start == DiffTextPosition(row: 1, offset: 2))
        #expect(selection.range(inRow: 1, length: 5)?.range == 2..<5)
        #expect(selection.range(inRow: 1, length: 5)?.includesLineBreak == true)
        #expect(selection.range(inRow: 2, length: 0)?.range == 0..<0)
        #expect(selection.range(inRow: 2, length: 0)?.includesLineBreak == true)
        #expect(selection.range(inRow: 3, length: 4)?.range == 0..<1)
        #expect(selection.range(inRow: 3, length: 4)?.includesLineBreak == false)
        #expect(selection.range(inRow: 4, length: 4) == nil)
        #expect(selection.range(inRow: 0, length: 4) == nil)
        // 空の選択と、次の行の先頭で終わる選択の最後の行
        let caret = DiffTextSelection(column: .left, anchor: DiffTextPosition(row: 1, offset: 1), head: DiffTextPosition(row: 1, offset: 1))
        #expect(caret.range(inRow: 1, length: 5) == nil)
        let toLineStart = DiffTextSelection(column: .left, anchor: DiffTextPosition(row: 1, offset: 1), head: DiffTextPosition(row: 2, offset: 0))
        #expect(toLineStart.range(inRow: 2, length: 5) == nil)
        #expect(toLineStart.range(inRow: 1, length: 5)?.includesLineBreak == true)
    }

    // MARK: - コピーする文字

    /// 並列表示の左右。詰め行と見出しは飛ばし、記号と行番号を含めない
    @Test func copiedTextInSideBySide() async throws {
        let rows = try await rows(.sideBySide)
        let first = try index(of: .context(old: 0, new: 0), in: rows)
        let filler = try index(of: .pair(old: nil, new: 3), in: rows)
        func text(_ column: DiffColumn, from start: DiffTextPosition, to end: DiffTextPosition) -> String {
            DiffRowText.text(
                of: DiffTextSelection(column: column, anchor: start, head: end),
                rows: rows, layout: .sideBySide, oldLines: Self.oldLines, newLines: Self.newLines
            )
        }
        let start = DiffTextPosition(row: first, offset: 2)
        #expect(text(.right, from: start, to: DiffTextPosition(row: filler, offset: 3)) == "pha\nBETA\ngamma\ndel")
        #expect(text(.left, from: start, to: DiffTextPosition(row: filler, offset: 3)) == "pha\nbeta\ngamma")
        // 逆向きに選んでも同じ
        #expect(text(.left, from: DiffTextPosition(row: filler, offset: 3), to: start) == "pha\nbeta\ngamma")
        // ファイル見出しとハンク見出しから選び始める
        #expect(text(.left, from: DiffTextPosition(row: 0, offset: 0), to: DiffTextPosition(row: first, offset: 5)) == "alpha")
        // 次の行の先頭までなら改行で終わる
        #expect(text(.right, from: start, to: DiffTextPosition(row: first + 1, offset: 0)) == "pha\n")
    }

    /// インライン表示は削除と追加の行を並びのまま写す
    @Test func copiedTextInline() async throws {
        let rows = try await rows(.inline)
        let first = try index(of: .context(old: 0, new: 0), in: rows)
        let added = try index(of: .added(new: 1), in: rows)
        let selection = DiffTextSelection(
            column: .left, anchor: DiffTextPosition(row: first, offset: 3), head: DiffTextPosition(row: added, offset: 2)
        )
        #expect(DiffRowText.text(of: selection, rows: rows, layout: .inline, oldLines: Self.oldLines, newLines: Self.newLines) == "ha\nbeta\nBE")
    }

    /// 行の選択は、列の本文を行ごとに改行を付けて写す。詰め行と見出しは飛ばす
    @Test func copiedTextOfRows() async throws {
        let sideBySide = try await rows(.sideBySide)
        let changed = IndexSet([
            try index(of: .pair(old: 1, new: 1), in: sideBySide), try index(of: .pair(old: nil, new: 3), in: sideBySide),
        ])
        func text(_ selected: IndexSet, _ column: DiffColumn, _ rows: [DiffRow], _ layout: DiffLayout) -> String {
            DiffRowText.text(ofRows: selected, column: column, in: rows, layout: layout, oldLines: Self.oldLines, newLines: Self.newLines)
        }
        #expect(text(changed, .left, sideBySide, .sideBySide) == "beta\n")
        #expect(text(changed, .right, sideBySide, .sideBySide) == "BETA\ndelta\n")
        let inline = try await rows(.inline)
        #expect(text(IndexSet(integersIn: 0..<inline.count), .left, inline, .inline) == "alpha\nbeta\nBETA\ngamma\ndelta\n")
        #expect(text(IndexSet(integersIn: 0..<inline.count), .right, inline, .inline) == "")
    }

    // MARK: - 検索の文字列

    /// 区間は行の順に左、右。詰め行は区間にならない
    @Test func segmentsInSideBySide() async throws {
        let rows = try await rows(.sideBySide)
        let segments = DiffTextSegments(rows: rows, layout: .sideBySide, oldLines: Self.oldLines, newLines: Self.newLines)
        let pair = try index(of: .pair(old: 1, new: 1), in: rows)
        let context = try index(of: .context(old: 2, new: 2), in: rows)
        let filler = try index(of: .pair(old: nil, new: 3), in: rows)
        #expect(segments.length == 33)
        #expect(segments.segments.map(\.range.lowerBound) == [0, 5, 10, 14, 18, 23, 28])
        #expect(segments.segments.map(\.column) == [.left, .right, .left, .right, .left, .right, .right])

        let found = try #require(segments.segment(containing: 14))
        #expect(found.row == pair && found.column == .right && found.line == DiffLineReference(side: .new, line: 1))
        #expect(segments.segment(containing: 33) == nil)
        #expect(segments.segment(containing: -1) == nil)

        // 一致の範囲と文字の選択の行き来
        let selection = try #require(segments.selection(for: 15..<17))
        #expect(selection == DiffTextSelection(
            column: .right, anchor: DiffTextPosition(row: pair, offset: 1), head: DiffTextPosition(row: pair, offset: 3)
        ))
        #expect(segments.range(of: selection) == 15..<17)
        // 区間をはみ出す範囲は、始まりの区間の末尾で止める
        #expect(segments.selection(for: 12..<20)?.head == DiffTextPosition(row: pair, offset: 4))
        // 詰め行の左は、後ろの最初の区間の先頭
        #expect(segments.index(of: DiffTextPosition(row: filler, offset: 0), column: .left) == 28)
        #expect(segments.index(of: DiffTextPosition(row: filler + 1, offset: 0), column: .left) == 33)
        // 見えている行の範囲
        #expect(segments.range(ofRows: pair..<(context + 1)) == 10..<28)
    }

    /// 空の行は区間にしない。インラインは 1 列
    @Test func segmentsSkipEmptyLines() async throws {
        let diff = try await fileDiff(["", "x"], ["", "y"])
        let rows = DiffRowBuilder.rows(for: diff, layout: .inline, context: 3).rows
        let segments = DiffTextSegments(rows: rows, layout: .inline, oldLines: ["", "x"], newLines: ["", "y"])
        #expect(segments.length == 2)
        #expect(segments.segments.map(\.line) == [DiffLineReference(side: .old, line: 1), DiffLineReference(side: .new, line: 1)])
        #expect(segments.segments.allSatisfy { $0.column == .left })
    }
}
