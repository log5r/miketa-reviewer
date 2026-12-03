import Foundation
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// シンタックスハイライトで塗る範囲の順序と分割（設計書 8.1）。
struct HighlightScheduleTests {
    /// 10 文字（改行を含む）の行を `count` 行
    private func lines(_ count: Int) -> LineIndex {
        LineIndex(String(repeating: "012345678\n", count: count))
    }

    /// 塗っていない範囲がなくなるまで選び続けた順
    private func order(unpainted: IndexSet, visible: Range<Int>, lineIndex: LineIndex, maximumLength: Int) -> [Range<Int>] {
        var unpainted = unpainted
        var result: [Range<Int>] = []
        while let range = HighlightSchedule.nextRange(
            unpainted: unpainted, visible: visible, lineIndex: lineIndex, maximumLength: maximumLength
        ) {
            result.append(range)
            unpainted.remove(integersIn: range)
        }
        return result
    }

    /// 表示範囲が先、次に先頭から前の順（表示範囲の後ろも先頭からの続きで塗る）
    @Test func visibleRangeComesFirst() {
        let lineIndex = lines(100)  // 1,000 文字
        let ranges = order(
            unpainted: IndexSet(integersIn: 0..<1_000), visible: 503..<597, lineIndex: lineIndex, maximumLength: 200
        )
        // 表示範囲は行の境界に広げる（500..<600）
        #expect(ranges.first == 500..<600)
        #expect(ranges == [500..<600, 0..<200, 200..<400, 400..<500, 600..<800, 800..<1_000])
    }

    /// 表示範囲がすでに塗ってあれば、文書の先頭から最初の未塗りを
    @Test func fromTheStartWhenVisibleIsPainted() {
        let lineIndex = lines(100)
        var unpainted = IndexSet(integersIn: 700..<720)
        unpainted.insert(integersIn: 0..<100)
        #expect(HighlightSchedule.nextRange(unpainted: unpainted, visible: 400..<500, lineIndex: lineIndex) == 0..<100)
        // 表示範囲にかかれば、それが先
        #expect(HighlightSchedule.nextRange(unpainted: unpainted, visible: 705..<706, lineIndex: lineIndex) == 700..<710)
    }

    /// 分割は行頭で区切る。1 行が上限より長ければ上限で区切る
    @Test func splitsAtLineStarts() {
        let lineIndex = lines(100)
        #expect(HighlightSchedule.limited(0..<1_000, in: lineIndex, maximumLength: 95) == 0..<90)
        #expect(HighlightSchedule.limited(5..<1_000, in: lineIndex, maximumLength: 95) == 5..<100)
        #expect(HighlightSchedule.limited(0..<50, in: lineIndex, maximumLength: 95) == 0..<50)

        let longLine = LineIndex(String(repeating: "x", count: 1_000) + "\nab")
        #expect(HighlightSchedule.limited(0..<1_003, in: longLine, maximumLength: 300) == 0..<300)
        #expect(HighlightSchedule.limited(900..<1_003, in: longLine, maximumLength: 50) == 900..<950)
    }

    /// どの範囲も上限を超えず、すべて合わせると元の範囲になる
    @Test func coversEverythingWithinTheLimit() {
        let lineIndex = LineIndex((0..<300).map { String(repeating: "a", count: $0 % 37) }.joined(separator: "\r\n"))
        let all = IndexSet(integersIn: 0..<lineIndex.utf16Length)
        let ranges = order(unpainted: all, visible: 2_000..<2_400, lineIndex: lineIndex, maximumLength: 128)
        var covered = IndexSet()
        for range in ranges {
            #expect(range.count <= 128)
            #expect(!covered.intersects(integersIn: range))
            covered.insert(integersIn: range)
        }
        #expect(covered == all)
    }

    @Test func lineRangeIncludesTheLineEnding() {
        let lineIndex = LineIndex("ab\r\ncd\ref\n")
        #expect(HighlightSchedule.lineRange(containing: 5..<5, in: lineIndex) == 4..<7)
        #expect(HighlightSchedule.lineRange(containing: 1..<5, in: lineIndex) == 0..<7)
        #expect(HighlightSchedule.lineRange(containing: 10..<10, in: lineIndex) == 10..<10)  // 末尾の空の行
        #expect(HighlightSchedule.lineRange(containing: 9..<10, in: lineIndex) == 7..<10)
    }

    // MARK: - 編集

    /// 編集の前の範囲を除き、後ろをずらし、塗り直す範囲を加える
    @Test func editShiftsUnpaintedRanges() {
        var unpainted = IndexSet(integersIn: 10..<20)
        unpainted.insert(integersIn: 50..<60)
        // 15..<52 を 3 文字に置き換える（長さ 100 → 66）
        let edit = TextEdit(range: 15..<52, replacementLength: 3)
        HighlightSchedule.apply(edit, to: &unpainted, repainting: 12..<20, length: 66)
        var expected = IndexSet(integersIn: 10..<20)
        expected.insert(integersIn: 18..<26)
        #expect(unpainted == expected)
    }

    @Test func editClampsToTheDocument() {
        var unpainted = IndexSet(integersIn: 0..<100)
        HighlightSchedule.apply(TextEdit(range: 50..<100, replacementLength: 0), to: &unpainted, repainting: nil, length: 50)
        #expect(unpainted == IndexSet(integersIn: 0..<50))
    }

    /// パースを待つ間の編集の後の位置に、変わった範囲を写す（はみ出す分は広げる）
    @Test func mapsRangesThroughALaterEdit() {
        let insertion = TextEdit(range: 10..<10, replacementLength: 5)
        #expect(HighlightSchedule.map(0..<5, through: insertion) == 0..<5)
        #expect(HighlightSchedule.map(20..<30, through: insertion) == 25..<35)
        #expect(HighlightSchedule.map(5..<12, through: insertion) == 5..<17)

        let deletion = TextEdit(range: 10..<20, replacementLength: 0)
        #expect(HighlightSchedule.map(12..<30, through: deletion) == 10..<20)
        #expect(HighlightSchedule.map(0..<15, through: deletion) == 0..<10)
        #expect(HighlightSchedule.map(25..<30, through: deletion) == 15..<20)
    }
}
