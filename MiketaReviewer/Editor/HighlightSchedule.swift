import Foundation
import SyntaxKit
import WorkspaceKit

/// シンタックスハイライトで、どこをどの順に塗るか（設計書 8.1 の「シンタックスハイライトの適用」）。
///
/// ビューに依存しない関数にしてテストする。位置はすべて UTF-16 単位で、今の本文の位置。
nonisolated enum HighlightSchedule {
    /// 1 回に塗る長さの上限（UTF-16 単位）。メインアクターを長く止めないため
    static let maximumPaintLength = 16_384

    /// 次に塗る範囲。塗っていない範囲がなければ nil。
    ///
    /// 表示範囲（行の境界に広げたもの）にかかる部分を先に、なければ文書の先頭から最初のものを選ぶ。
    /// 長さは `maximumLength` までにし、区切りは行頭に合わせる（1 行がそれより長ければ上限で区切る）。
    ///
    /// 表示範囲の外を前から順に塗るのは、NSTextStorage が属性の区間を配列で持ち、区間を増やすたびに後ろの区間を
    /// 詰め直すため。塗り終えた区間が後ろに多いほど遅くなる（10 万行で、後ろに 20 回分の区間があると 1 回に
    /// 80 ミリ秒。実機）。前から塗れば、後ろにあるのは表示範囲の分だけになる
    static func nextRange(
        unpainted: IndexSet,
        visible: Range<Int>,
        lineIndex: LineIndex,
        maximumLength: Int = maximumPaintLength
    ) -> Range<Int>? {
        guard !unpainted.isEmpty else { return nil }
        let visibleLines = lineRange(containing: visible, in: lineIndex)
        let candidate = unpainted.rangeView(of: visibleLines).first ?? unpainted.rangeView.first
        guard let candidate else { return nil }
        return limited(candidate, in: lineIndex, maximumLength: maximumLength)
    }

    /// `range` を含む行の全体（終わりの改行を含む）。範囲は文書の中に収める
    static func lineRange(containing range: Range<Int>, in lineIndex: LineIndex) -> Range<Int> {
        let length = lineIndex.utf16Length
        let lower = min(max(range.lowerBound, 0), length)
        let upper = min(max(range.upperBound, lower), length)
        let first = lineIndex.line(containing: lower)
        let last = lineIndex.line(containing: upper)
        return lineIndex.lineStart(first)..<lineIndex.rangeIncludingLineEnding(ofLine: last).upperBound
    }

    /// 長すぎる範囲を、上限より前の最後の行頭で区切る
    static func limited(_ range: Range<Int>, in lineIndex: LineIndex, maximumLength: Int) -> Range<Int> {
        guard range.count > maximumLength else { return range }
        let limit = range.lowerBound + maximumLength
        let lineStart = lineIndex.lineStart(lineIndex.line(containing: min(limit, lineIndex.utf16Length)))
        let end = lineStart > range.lowerBound ? lineStart : limit
        return range.lowerBound..<end
    }

    /// 編集を塗っていない範囲に写す。編集の前の範囲を除いて後ろをずらし、`repaint`（編集後の位置）を加える。
    /// 結果は `0..<length` に収める
    static func apply(_ edit: TextEdit, to unpainted: inout IndexSet, repainting repaint: Range<Int>?, length: Int) {
        unpainted.remove(integersIn: edit.range)
        unpainted.shift(startingAt: edit.range.upperBound, by: edit.changeInLength)
        if let repaint {
            unpainted.insert(integersIn: repaint)
        }
        clamp(&unpainted, to: length)
    }

    /// 前の文書の範囲を、その後に行った編集（`edit`）の後の位置に写す。編集の中にかかる部分は編集後の範囲に広げる
    static func map(_ range: Range<Int>, through edit: TextEdit) -> Range<Int> {
        func position(_ offset: Int, isUpper: Bool) -> Int {
            if offset < edit.range.lowerBound || (offset == edit.range.lowerBound && !isUpper) { return offset }
            if offset > edit.range.upperBound || (offset == edit.range.upperBound && isUpper && !edit.range.isEmpty) {
                return offset + edit.changeInLength
            }
            return isUpper ? edit.newRange.upperBound : edit.range.lowerBound
        }
        let lower = position(range.lowerBound, isUpper: false)
        let upper = max(position(range.upperBound, isUpper: true), lower)
        return lower..<upper
    }

    static func clamp(_ set: inout IndexSet, to length: Int) {
        if let last = set.last, last >= length {
            set.remove(integersIn: max(length, 0)..<(last + 1))
        }
        if let first = set.first, first < 0 {
            set.remove(integersIn: first..<0)
        }
    }
}
