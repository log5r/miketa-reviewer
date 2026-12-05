/// 差分の表示の形（仕様 DF-01）
public enum DiffLayout: Sendable, Hashable, CaseIterable {
    /// 並列。旧側と新側を 1 つの行の左右に置く
    case sideBySide
    /// インライン。削除の行の後に追加の行を並べる
    case inline
}

/// 1 つのファイルの差分（設計書 8.2）
public struct FileDiff: Sendable, Hashable {
    public var old: DiffText
    public var new: DiffText
    public var lines: LineDiff

    public init(old: DiffText, new: DiffText, lines: LineDiff) {
        self.old = old
        self.new = new
        self.lines = lines
    }
}

/// 折りたたんだ、変更のない行（仕様 DF-04）
public struct DiffGap: Sendable, Hashable {
    /// 変更のない領域の番号。変更 i の前が i、最後の変更の後が変更の数
    public var region: Int
    /// 隠れている旧側の行
    public var old: Range<Int>
    /// 隠れている新側の行（旧側と同じ数）
    public var new: Range<Int>

    public init(region: Int, old: Range<Int>, new: Range<Int>) {
        self.region = region
        self.old = old
        self.new = new
    }
}

/// ハンク: 続けて表示する、文脈と変更の行のまとまり
public struct DiffHunk: Sendable, Hashable {
    /// ハンクが表示する旧側の行（文脈を含む）
    public var old: Range<Int>
    /// ハンクが表示する新側の行
    public var new: Range<Int>
    /// 含む変更（`LineDiff.changes` の番号）
    public var changes: Range<Int>
    /// 直前の折りたたみの領域の番号。ファイルの先頭から始まるハンクは nil。見出しの行の識別子にする
    public var precedingRegion: Int?

    public init(old: Range<Int>, new: Range<Int>, changes: Range<Int>, precedingRegion: Int?) {
        self.old = old
        self.new = new
        self.changes = changes
        self.precedingRegion = precedingRegion
    }

    /// 「@@ -1,7 +1,8 @@」。git と同じく、行番号は 1 始まりで、行数が 1 なら省き、0 なら直前の行の番号にする
    public var header: String {
        "@@ -\(Self.describe(old)) +\(Self.describe(new)) @@"
    }

    private static func describe(_ range: Range<Int>) -> String {
        switch range.count {
        case 0: "\(range.lowerBound),0"
        case 1: "\(range.lowerBound + 1)"
        default: "\(range.lowerBound + 1),\(range.count)"
        }
    }
}

/// 差分ビューアの 1 行（設計書 8.2）。行番号は 0 始まり
public enum DiffRow: Sendable, Hashable, Identifiable {
    /// ファイル見出し
    case fileHeader
    /// 折りたたんだ、変更のない行
    case collapsed(DiffGap)
    /// ハンク見出し
    case hunkHeader(DiffHunk)
    /// 文脈の行（両方の表示）
    case context(old: Int, new: Int)
    /// 削除の行（インライン）
    case removed(old: Int)
    /// 追加の行（インライン）
    case added(new: Int)
    /// 並列の変更の行。nil の側は詰め行
    case pair(old: Int?, new: Int?)
    /// レビューコメントの行（RV-02。T71）。値はコメントの識別子
    case comment(Int)

    /// 展開の前後で保たれる識別子
    public enum ID: Sendable, Hashable {
        case fileHeader
        case collapsed(region: Int)
        case hunkHeader(precedingRegion: Int?)
        case line(old: Int?, new: Int?)
        case comment(Int)
    }

    public var id: ID {
        switch self {
        case .fileHeader: .fileHeader
        case .collapsed(let gap): .collapsed(region: gap.region)
        case .hunkHeader(let hunk): .hunkHeader(precedingRegion: hunk.precedingRegion)
        case .context(let old, let new): .line(old: old, new: new)
        case .removed(let old): .line(old: old, new: nil)
        case .added(let new): .line(old: nil, new: new)
        case .pair(let old, let new): .line(old: old, new: new)
        case .comment(let id): .comment(id)
        }
    }
}

/// 組み立てた行モデル
public struct DiffRows: Sendable, Hashable {
    public var rows: [DiffRow]
    public var hunks: [DiffHunk]
    /// 変更ごとの行の範囲（`LineDiff.changes` と同じ順）。次・前の変更への移動とスクローラの印に使う（DF-06）
    public var changeRows: [Range<Int>]
    /// 末尾の改行がない旧側の行。印を付ける
    public var oldLineWithoutBreak: Int?
    /// 末尾の改行がない新側の行
    public var newLineWithoutBreak: Int?
}

/// レビューコメントを差し込む場所（RV-02、DF-16。T71。設計書 8.2 の「コメントの行」）
public struct DiffCommentAnchor: Sendable, Hashable {
    /// コメントの識別子（アプリが決める）
    public var id: Int
    public var side: DiffSide
    /// コメントの範囲の最後の行（0 始まり）
    public var line: Int

    public init(id: Int, side: DiffSide, line: Int) {
        self.id = id
        self.side = side
        self.line = line
    }
}

extension DiffRows {
    /// コメントの行を差し込んだ行。置く場所は、コメントの側のその行を表す行の直後（隠れていれば、その折りたたみの行の直後。
    /// どの行にもなければ末尾）。同じ場所のコメントは渡した順に並べる。`changeRows` は差し込んだ分だけずらす
    public func insertingComments(_ anchors: [DiffCommentAnchor]) -> DiffRows {
        guard !anchors.isEmpty else { return self }
        // 行の位置ごとの、その直後に置くコメント
        var after: [Int: [Int]] = [:]
        var trailing: [Int] = []
        for anchor in anchors {
            if let row = rowIndex(showing: anchor.side, line: anchor.line) {
                after[row, default: []].append(anchor.id)
            } else {
                trailing.append(anchor.id)
            }
        }
        var result = self
        result.rows.removeAll(keepingCapacity: true)
        result.rows.reserveCapacity(rows.count + anchors.count)
        // 元の行の位置から新しい位置へのずれ（`changeRows` を直すため）
        var shifts: [Int] = []
        shifts.reserveCapacity(rows.count + 1)
        for (index, row) in rows.enumerated() {
            shifts.append(result.rows.count - index)
            result.rows.append(row)
            for id in after[index] ?? [] {
                result.rows.append(.comment(id))
            }
        }
        shifts.append(result.rows.count - rows.count)
        for id in trailing {
            result.rows.append(.comment(id))
        }
        result.changeRows = changeRows.map { range in
            // 変更の中の行の後に差し込んだコメントも、変更の範囲に含める（範囲の最後の行の後のコメントは含めない）
            let lower = range.lowerBound + shifts[range.lowerBound]
            let lastRow = range.upperBound - 1
            let upper = range.isEmpty ? lower : lastRow + shifts[lastRow] + 1
            return lower..<upper
        }
        return result
    }

    /// 側のその行を表す行（隠れていれば、それを含む折りたたみの行）の位置
    private func rowIndex(showing side: DiffSide, line: Int) -> Int? {
        rows.firstIndex { row in
            switch row {
            case .collapsed(let gap):
                return (side == .old ? gap.old : gap.new).contains(line)
            case .context(let old, let new):
                return (side == .old ? old : new) == line
            case .removed(let old):
                return side == .old && old == line
            case .added(let new):
                return side == .new && new == line
            case .pair(let old, let new):
                return (side == .old ? old : new) == line
            case .fileHeader, .hunkHeader, .comment:
                return false
            }
        }
    }
}

/// 段階的な展開の向き（仕様 DF-04）
public enum DiffExpansionDirection: Sendable, Hashable, CaseIterable {
    /// 折りたたみの末尾から見せる（下のハンクの前に行が増える）
    case up
    /// 折りたたみの先頭から見せる（上のハンクの続きに行が増える）
    case down
    /// 残りをすべて見せる
    case all
}

/// 折りたたみの展開の状態。差分の結果に結び付くので、差分を計算し直したら捨てる
public struct DiffExpansions: Sendable, Hashable {
    /// 1 回に見せる行数。暫定の値（GitHub と同じ。設計書 11 章）
    public static let defaultStep = 20

    /// 領域の上の端と下の端から見せた行の数
    struct Revealed: Sendable, Hashable {
        var top = 0
        var bottom = 0
    }

    private(set) var revealed: [Int: Revealed] = [:]

    public init() {}

    public mutating func expand(_ gap: DiffGap, _ direction: DiffExpansionDirection, step: Int = defaultStep) {
        let count = gap.old.count
        switch direction {
        case .up: revealed[gap.region, default: Revealed()].bottom += min(max(step, 0), count)
        case .down: revealed[gap.region, default: Revealed()].top += min(max(step, 0), count)
        case .all: revealed[gap.region, default: Revealed()].top += count
        }
    }

    func revealed(in region: Int) -> Revealed {
        revealed[region] ?? Revealed()
    }
}

/// 行差分から差分ビューアの行モデルを組み立てる（設計書 8.2、仕様 DF-01、DF-04、DF-05、DF-06）
public enum DiffRowBuilder {
    /// - Parameters:
    ///   - context: 変更の前後に見せる、変更のない行の数（0 以上）
    public static func rows(
        for diff: FileDiff, layout: DiffLayout, context: Int, expansions: DiffExpansions = DiffExpansions()
    ) -> DiffRows {
        let changes = diff.lines.changes
        let context = max(context, 0)
        var builder = Builder(changeCount: changes.count, estimatedRows: estimatedRowCount(diff, context: context))

        for region in 0...changes.count {
            let oldStart = region == 0 ? 0 : changes[region - 1].old.upperBound
            let oldEnd = region == changes.count ? diff.old.lineCount : changes[region].old.lowerBound
            let newStart = region == 0 ? 0 : changes[region - 1].new.upperBound
            let length = oldEnd - oldStart

            let shown = expansions.revealed(in: region)
            let top = min(length, (region > 0 ? context : 0) + shown.top)
            let bottom = min(length - top, (region < changes.count ? context : 0) + shown.bottom)

            for offset in 0..<top {
                builder.appendContext(old: oldStart + offset, new: newStart + offset, nextChange: region)
            }
            if top + bottom < length {
                builder.closeHunk()
                builder.rows.append(.collapsed(DiffGap(
                    region: region,
                    old: (oldStart + top)..<(oldEnd - bottom),
                    new: (newStart + top)..<(newStart + length - bottom))))
                builder.precedingRegion = region
            }
            for offset in (length - bottom)..<length {
                builder.appendContext(old: oldStart + offset, new: newStart + offset, nextChange: region)
            }

            guard region < changes.count else { break }
            let change = changes[region]
            builder.openHunk(old: change.old.lowerBound, new: change.new.lowerBound, change: region)
            let first = builder.rows.count
            switch layout {
            case .inline:
                for line in change.old { builder.rows.append(.removed(old: line)) }
                for line in change.new { builder.rows.append(.added(new: line)) }
            case .sideBySide:
                for offset in 0..<max(change.old.count, change.new.count) {
                    builder.rows.append(.pair(
                        old: offset < change.old.count ? change.old.lowerBound + offset : nil,
                        new: offset < change.new.count ? change.new.lowerBound + offset : nil))
                }
            }
            builder.changeRows.append(first..<builder.rows.count)
            builder.extendHunk(old: change.old.upperBound, new: change.new.upperBound, change: region)
        }
        builder.closeHunk()

        return DiffRows(
            rows: builder.rows,
            hunks: builder.hunks,
            changeRows: builder.changeRows,
            oldLineWithoutBreak: diff.old.endsWithLineBreak ? nil : diff.old.lineCount - 1,
            newLineWithoutBreak: diff.new.endsWithLineBreak ? nil : diff.new.lineCount - 1)
    }

    /// 1 つの変更だけの行（ガターの変更マーカーのポップオーバー。仕様 ED-07、T50）。
    /// ファイル見出し、ハンク見出し、折りたたみの行を作らない。前後の文脈は、隣の変更までの変更のない行に収める。
    /// 行番号はファイル全体のもので、`hunks` と `changeRows` は 1 つずつになる
    /// - Parameters:
    ///   - index: `diff.lines.changes` の番号（範囲内であること）
    ///   - context: 変更の前後に見せる、変更のない行の数（0 以上）
    public static func rows(forChange index: Int, in diff: FileDiff, layout: DiffLayout, context: Int) -> DiffRows {
        let changes = diff.lines.changes
        let change = changes[index]
        let context = max(context, 0)
        let previousEnd = index == 0 ? 0 : changes[index - 1].old.upperBound
        let nextStart = index + 1 < changes.count ? changes[index + 1].old.lowerBound : diff.old.lineCount
        let top = min(context, change.old.lowerBound - previousEnd)
        let bottom = min(context, nextStart - change.old.upperBound)

        var rows: [DiffRow] = []
        rows.reserveCapacity(top + bottom + change.old.count + change.new.count)
        for offset in stride(from: top, to: 0, by: -1) {
            rows.append(.context(old: change.old.lowerBound - offset, new: change.new.lowerBound - offset))
        }
        let first = rows.count
        switch layout {
        case .inline:
            for line in change.old { rows.append(.removed(old: line)) }
            for line in change.new { rows.append(.added(new: line)) }
        case .sideBySide:
            for offset in 0..<max(change.old.count, change.new.count) {
                rows.append(.pair(
                    old: offset < change.old.count ? change.old.lowerBound + offset : nil,
                    new: offset < change.new.count ? change.new.lowerBound + offset : nil))
            }
        }
        let changeRows = first..<rows.count
        for offset in 0..<bottom {
            rows.append(.context(old: change.old.upperBound + offset, new: change.new.upperBound + offset))
        }
        let hunk = DiffHunk(
            old: (change.old.lowerBound - top)..<(change.old.upperBound + bottom),
            new: (change.new.lowerBound - top)..<(change.new.upperBound + bottom),
            changes: index..<(index + 1),
            precedingRegion: nil)
        return DiffRows(
            rows: rows,
            hunks: [hunk],
            changeRows: [changeRows],
            oldLineWithoutBreak: diff.old.endsWithLineBreak ? nil : diff.old.lineCount - 1,
            newLineWithoutBreak: diff.new.endsWithLineBreak ? nil : diff.new.lineCount - 1)
    }

    /// 行の数の見積もり（配列の確保に使う）
    private static func estimatedRowCount(_ diff: FileDiff, context: Int) -> Int {
        var count = 2
        for change in diff.lines.changes {
            count += change.old.count + change.new.count + 2 * context + 2
        }
        return min(count, diff.old.lineCount + diff.new.lineCount + 2 * diff.lines.changes.count + 2)
    }

    /// 組み立ての途中の状態
    private struct Builder {
        var rows: [DiffRow] = [.fileHeader]
        var hunks: [DiffHunk] = []
        var changeRows: [Range<Int>] = []
        /// 次に開くハンクの直前の折りたたみの領域
        var precedingRegion: Int?
        /// 開いているハンクと、その見出しの行の位置
        var open: (hunk: DiffHunk, headerRow: Int)?

        init(changeCount: Int, estimatedRows: Int) {
            rows.reserveCapacity(estimatedRows)
            changeRows.reserveCapacity(changeCount)
        }

        /// ハンクが開いていなければ、見出しの行を置いて開く
        mutating func openHunk(old: Int, new: Int, change: Int) {
            guard open == nil else { return }
            let hunk = DiffHunk(old: old..<old, new: new..<new, changes: change..<change,
                                precedingRegion: precedingRegion)
            open = (hunk, rows.count)
            rows.append(.hunkHeader(hunk))
        }

        mutating func extendHunk(old: Int, new: Int, change: Int?) {
            guard var current = open else { return }
            current.hunk.old = current.hunk.old.lowerBound..<old
            current.hunk.new = current.hunk.new.lowerBound..<new
            if let change {
                current.hunk.changes = current.hunk.changes.lowerBound..<(change + 1)
            }
            open = current
        }

        /// 文脈の行を置く。ハンクが開いていなければ、次に来る変更の番号から開く（変更はまだ含まない）
        mutating func appendContext(old: Int, new: Int, nextChange: Int) {
            openHunk(old: old, new: new, change: nextChange)
            rows.append(.context(old: old, new: new))
            extendHunk(old: old + 1, new: new + 1, change: nil)
        }

        mutating func closeHunk() {
            guard let current = open else { return }
            rows[current.headerRow] = .hunkHeader(current.hunk)
            hunks.append(current.hunk)
            open = nil
        }
    }
}
