import DiffCore
import Testing

/// コメントの行の差し込み（設計書 8.2 の「コメントの行」。仕様 RV-02、DF-16。T71）
struct DiffCommentRowsTests {
    /// 「l0」〜「l9」の 10 行の l4 を x と y に置き換えた差分
    private func fileDiff() async throws -> FileDiff {
        let old = (0..<10).map { "l\($0)\n" }
        var new = old
        new.replaceSubrange(4..<5, with: ["x\n", "y\n"])
        let oldText = DiffText(lines: old), newText = DiffText(lines: new)
        return FileDiff(old: oldText, new: newText, lines: try await LineDiffer.diff(from: oldText, to: newText))
    }

    private func rows(_ layout: DiffLayout, context: Int = 1) async throws -> DiffRows {
        DiffRowBuilder.rows(for: try await fileDiff(), layout: layout, context: context)
    }

    /// インラインでは、旧側は削除と文脈の行、新側は追加と文脈の行の直後に置く。同じ場所は渡した順
    @Test func inlineCommentsFollowTheirLines() async throws {
        let base = try await rows(.inline)
        let result = base.insertingComments([
            DiffCommentAnchor(id: 1, side: .new, line: 5),
            DiffCommentAnchor(id: 2, side: .old, line: 4),
            DiffCommentAnchor(id: 3, side: .new, line: 5),
            DiffCommentAnchor(id: 4, side: .old, line: 3),
        ])
        #expect(Array(result.rows[3...]) == [
            .context(old: 3, new: 3),
            .comment(4),
            .removed(old: 4),
            .comment(2),
            .added(new: 4),
            .added(new: 5),
            .comment(1),
            .comment(3),
            .context(old: 5, new: 6),
            .collapsed(DiffGap(region: 1, old: 6..<10, new: 7..<11)),
        ])
        // 変更の中のコメントは変更の範囲に含め、変更の最後の行の後のコメントは含めない
        #expect(base.changeRows == [4..<7])
        #expect(result.changeRows == [5..<9])
        #expect(result.rows[result.changeRows[0]].contains(.comment(2)))
        #expect(!result.rows[result.changeRows[0]].contains(.comment(1)))
        #expect(result.hunks == base.hunks)
        #expect(result.rows.map(\.id).contains(.comment(4)))
    }

    /// 並列では、その側の行を表す行（変更の行の対か文脈の行）の直後に置く
    @Test func sideBySideCommentsFollowTheirLines() async throws {
        let result = try await rows(.sideBySide).insertingComments([
            DiffCommentAnchor(id: 1, side: .old, line: 4),
            DiffCommentAnchor(id: 2, side: .new, line: 5),
            DiffCommentAnchor(id: 3, side: .new, line: 6),
        ])
        #expect(Array(result.rows[3...8]) == [
            .context(old: 3, new: 3),
            .pair(old: 4, new: 4),
            .comment(1),
            .pair(old: nil, new: 5),
            .comment(2),
            .context(old: 5, new: 6),
        ])
        #expect(result.rows[9] == .comment(3))
        #expect(result.changeRows == [4..<7])
    }

    /// 隠れた行のコメントは、その折りたたみの行の直後に置く。どの行にもないものは末尾
    @Test func hiddenAndMissingLinesUseTheCollapsedRowOrTheEnd() async throws {
        let result = try await rows(.inline).insertingComments([
            DiffCommentAnchor(id: 1, side: .old, line: 0),
            DiffCommentAnchor(id: 2, side: .new, line: 9),
            DiffCommentAnchor(id: 3, side: .new, line: 99),
        ])
        #expect(Array(result.rows[0...3]) == [
            .fileHeader,
            .collapsed(DiffGap(region: 0, old: 0..<3, new: 0..<3)),
            .comment(1),
            .hunkHeader(result.hunks[0]),
        ])
        #expect(Array(result.rows.suffix(3)) == [
            .collapsed(DiffGap(region: 1, old: 6..<10, new: 7..<11)),
            .comment(2),
            .comment(3),
        ])

        // 展開すると、行の直後に移る（識別子は保たれる）
        var expansions = DiffExpansions()
        expansions.expand(DiffGap(region: 0, old: 0..<3, new: 0..<3), .all)
        let expanded = DiffRowBuilder.rows(for: try await fileDiff(), layout: .inline, context: 1, expansions: expansions)
            .insertingComments([DiffCommentAnchor(id: 1, side: .old, line: 0)])
        #expect(Array(expanded.rows[0...3]) == [.fileHeader, .hunkHeader(expanded.hunks[0]), .context(old: 0, new: 0), .comment(1)])
    }

    /// コメントがなければそのまま返す。コメントの行は列に行を出さない
    @Test func noCommentsKeepTheRows() async throws {
        let base = try await rows(.sideBySide)
        #expect(base.insertingComments([]) == base)
        #expect(DiffRow.comment(1).line(in: .left, layout: .sideBySide) == nil)
        #expect(DiffRow.comment(1).line(in: .left, layout: .inline) == nil)
    }
}
