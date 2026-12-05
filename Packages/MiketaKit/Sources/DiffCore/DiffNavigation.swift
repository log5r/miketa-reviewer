/// 差分の表の列（T45。設計書 8.2 の「移動、選択、コピー、検索」）。並列表示の左右。インライン表示は `.left` だけを使う
public enum DiffColumn: Sendable, Hashable, CaseIterable {
    case left
    case right
}

/// 比べる 2 つの側
public enum DiffSide: Sendable, Hashable {
    case old
    case new
}

/// 片側の行（0 始まり）
public struct DiffLineReference: Sendable, Hashable {
    public var side: DiffSide
    public var line: Int

    public init(side: DiffSide, line: Int) {
        self.side = side
        self.line = line
    }
}

extension DiffRow {
    /// 列に出す行。詰め行、見出し、折りたたみの行は nil。
    /// インライン表示の文脈の行は新側の本文を出す（差分ビューの描き方と同じ）
    public func line(in column: DiffColumn, layout: DiffLayout) -> DiffLineReference? {
        switch layout {
        case .sideBySide:
            return switch (self, column) {
            case (.context(let old, _), .left): DiffLineReference(side: .old, line: old)
            case (.context(_, let new), .right): DiffLineReference(side: .new, line: new)
            case (.pair(let old, _), .left): old.map { DiffLineReference(side: .old, line: $0) }
            case (.pair(_, let new), .right): new.map { DiffLineReference(side: .new, line: $0) }
            case (.removed(let old), .left): DiffLineReference(side: .old, line: old)
            case (.added(let new), .right): DiffLineReference(side: .new, line: new)
            default: nil
            }
        case .inline:
            guard column == .left else { return nil }
            return switch self {
            case .context(_, let new): DiffLineReference(side: .new, line: new)
            case .removed(let old): DiffLineReference(side: .old, line: old)
            case .added(let new): DiffLineReference(side: .new, line: new)
            case .pair(let old, let new):
                old.map { DiffLineReference(side: .old, line: $0) } ?? new.map { DiffLineReference(side: .new, line: $0) }
            case .fileHeader, .collapsed, .hunkHeader, .comment: nil
            }
        }
    }
}

/// 移る向き
public enum DiffNavigationDirection: Sendable, Hashable {
    case next
    case previous
}

/// 次・前の変更（T45。仕様 DF-06）
public enum DiffChangeNavigation {
    /// 移る先の変更の番号（`changeRows` の位置）。nil はファイルの端（次・前のファイルへ移る）。
    /// - Parameters:
    ///   - changeRows: 変更ごとの行の範囲（`DiffRows.changeRows`）
    ///   - position: 基準の行の範囲（選択か、見えている先頭の行。空の範囲でもよい）。nil なら、次は最初の変更、前は最後の変更
    /// - Returns: 次は `position` の後ろ（`upperBound` 以降）で始まる最初の変更、前は `position` より前で始まる最後の変更
    public static func target(in changeRows: [Range<Int>], direction: DiffNavigationDirection, from position: Range<Int>?) -> Int? {
        guard let position else {
            return direction == .next ? changeRows.indices.first : changeRows.indices.last
        }
        switch direction {
        case .next:
            return changeRows.firstIndex { $0.lowerBound >= position.upperBound }
        case .previous:
            return changeRows.lastIndex { $0.lowerBound < position.lowerBound }
        }
    }
}
