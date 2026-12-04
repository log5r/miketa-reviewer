import Foundation

/// 差分の表の中の文字の位置（T45。設計書 8.2 の「移動、選択、コピー、検索」）。行は表の行の番号、位置は行の本文の中の UTF-16 の位置
public struct DiffTextPosition: Sendable, Hashable, Comparable {
    public var row: Int
    public var offset: Int

    public init(row: Int, offset: Int) {
        self.row = row
        self.offset = offset
    }

    public static func < (lhs: DiffTextPosition, rhs: DiffTextPosition) -> Bool {
        (lhs.row, lhs.offset) < (rhs.row, rhs.offset)
    }
}

/// 1 つの列の中の文字の選択。並列表示で左右をまたがない
public struct DiffTextSelection: Sendable, Hashable {
    public var column: DiffColumn
    /// 選び始めた位置
    public var anchor: DiffTextPosition
    /// 選んでいる先の位置（ドラッグで動く側）
    public var head: DiffTextPosition

    public init(column: DiffColumn, anchor: DiffTextPosition, head: DiffTextPosition) {
        self.column = column
        self.anchor = anchor
        self.head = head
    }

    public var start: DiffTextPosition { min(anchor, head) }
    public var end: DiffTextPosition { max(anchor, head) }
    public var isEmpty: Bool { anchor == head }
    /// 選択にかかる表の行
    public var rows: ClosedRange<Int> { start.row...end.row }

    /// 行の中で選んでいる範囲。`includesLineBreak` は行の末尾の改行も選んでいる（次の行まで続く）こと。行にかからなければ nil
    /// - Parameter length: 行の本文の長さ（UTF-16）
    public func range(inRow row: Int, length: Int) -> (range: Range<Int>, includesLineBreak: Bool)? {
        guard !isEmpty, rows.contains(row) else { return nil }
        let lower = row == start.row ? min(max(start.offset, 0), length) : 0
        let upper = row == end.row ? min(max(end.offset, lower), length) : length
        let includesLineBreak = row < end.row
        guard lower < upper || includesLineBreak else { return nil }
        return (lower..<upper, includesLineBreak)
    }
}

/// 差分の表から写す文字（T45。仕様 DF-06 のコピー）。記号と行番号を含めず、詰め行、見出し、折りたたみの行は飛ばす。改行は LF
public enum DiffRowText {
    /// 片側の行の本文
    public static func text(of reference: DiffLineReference, oldLines: [String], newLines: [String]) -> String {
        let lines = reference.side == .old ? oldLines : newLines
        return lines.indices.contains(reference.line) ? lines[reference.line] : ""
    }

    /// 文字の選択の文字
    public static func text(
        of selection: DiffTextSelection, rows: [DiffRow], layout: DiffLayout, oldLines: [String], newLines: [String]
    ) -> String {
        guard !selection.isEmpty, !rows.isEmpty else { return "" }
        let start = selection.start
        let end = selection.end
        let first = max(start.row, 0)
        let last = min(end.row, rows.count - 1)
        guard first <= last else { return "" }
        var pieces: [String] = []
        for row in first...last {
            guard let reference = rows[row].line(in: selection.column, layout: layout) else { continue }
            let line = text(of: reference, oldLines: oldLines, newLines: newLines)
            let utf16 = line.utf16
            let lower = row == start.row ? min(max(start.offset, 0), utf16.count) : 0
            let upper = row == end.row ? min(max(end.offset, lower), utf16.count) : utf16.count
            let from = utf16.index(utf16.startIndex, offsetBy: lower)
            let to = utf16.index(utf16.startIndex, offsetBy: upper)
            pieces.append(String(utf16[from..<to]) ?? String(line[from..<to]))
        }
        return pieces.joined(separator: "\n")
    }

    /// 選んだ行の、列の本文。行ごとに末尾に改行を付ける
    public static func text(
        ofRows selected: IndexSet, column: DiffColumn, in rows: [DiffRow], layout: DiffLayout, oldLines: [String], newLines: [String]
    ) -> String {
        var result = ""
        for row in selected where rows.indices.contains(row) {
            guard let reference = rows[row].line(in: column, layout: layout) else { continue }
            result += text(of: reference, oldLines: oldLines, newLines: newLines)
            result += "\n"
        }
        return result
    }
}

/// 検索（`NSTextFinderClient`）に見せる 1 つの文字列（T45）。
///
/// 表の行の順に、行の片側（並列では左、右の順）の本文を区間としてつなぐ。区間ごとに検索の境界にするので、行をまたいで一致しない。
/// 空の本文は区間にしない
public struct DiffTextSegments: Sendable {
    /// 1 つの区間（行の片側の本文）
    public struct Segment: Sendable, Hashable {
        public var row: Int
        public var column: DiffColumn
        public var line: DiffLineReference
        /// つないだ文字列の中の範囲（UTF-16）
        public var range: Range<Int>
    }

    public let segments: [Segment]
    public let length: Int

    public init(rows: [DiffRow], layout: DiffLayout, oldLines: [String], newLines: [String]) {
        var segments: [Segment] = []
        var location = 0
        let columns: [DiffColumn] = layout == .sideBySide ? [.left, .right] : [.left]
        for (index, row) in rows.enumerated() {
            for column in columns {
                guard let reference = row.line(in: column, layout: layout) else { continue }
                let count = DiffRowText.text(of: reference, oldLines: oldLines, newLines: newLines).utf16.count
                guard count > 0 else { continue }
                segments.append(Segment(row: index, column: column, line: reference, range: location..<(location + count)))
                location += count
            }
        }
        self.segments = segments
        length = location
    }

    /// `index` を含む区間の番号
    public func segmentIndex(containing index: Int) -> Int? {
        guard index >= 0, index < length else { return nil }
        var low = 0
        var high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if segments[middle].range.upperBound <= index {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low < segments.count && segments[low].range.contains(index) ? low : nil
    }

    public func segment(containing index: Int) -> Segment? {
        segmentIndex(containing: index).map { segments[$0] }
    }

    /// 表の行と列の位置を、つないだ文字列の位置にする。その行と列に区間がなければ（詰め行、空の行など）、後ろの最初の区間の先頭
    public func index(of position: DiffTextPosition, column: DiffColumn) -> Int {
        func key(_ row: Int, _ column: DiffColumn) -> (Int, Int) { (row, column == .left ? 0 : 1) }
        let target = key(position.row, column)
        var low = 0
        var high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if key(segments[middle].row, segments[middle].column) < target {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low < segments.count else { return length }
        let segment = segments[low]
        guard segment.row == position.row, segment.column == column else { return segment.range.lowerBound }
        return segment.range.lowerBound + min(max(position.offset, 0), segment.range.count)
    }

    /// 文字の選択の、つないだ文字列の範囲
    public func range(of selection: DiffTextSelection) -> Range<Int> {
        let lower = index(of: selection.start, column: selection.column)
        let upper = index(of: selection.end, column: selection.column)
        return lower..<max(lower, upper)
    }

    /// つないだ文字列の範囲を文字の選択にする。範囲は 1 つの区間の中にあるものとし、終わりが別の区間にあれば始まりの区間の末尾で止める
    public func selection(for range: Range<Int>) -> DiffTextSelection? {
        guard let first = segment(containing: range.lowerBound) ?? (range.isEmpty ? segment(containing: range.lowerBound - 1) : nil) else {
            return nil
        }
        let upper = min(range.upperBound, first.range.upperBound)
        return DiffTextSelection(
            column: first.column,
            anchor: DiffTextPosition(row: first.row, offset: range.lowerBound - first.range.lowerBound),
            head: DiffTextPosition(row: first.row, offset: upper - first.range.lowerBound)
        )
    }

    /// 表の行の範囲にかかる、つないだ文字列の範囲（見えている行の範囲を検索に渡す）
    public func range(ofRows rows: Range<Int>) -> Range<Int> {
        let lower = index(of: DiffTextPosition(row: rows.lowerBound, offset: 0), column: .left)
        let upper = index(of: DiffTextPosition(row: rows.upperBound, offset: 0), column: .left)
        return lower..<max(lower, upper)
    }
}
