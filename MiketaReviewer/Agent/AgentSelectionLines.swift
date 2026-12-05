import DiffCore
import Foundation
import WorkspaceKit

/// 選択範囲から、参照の行の範囲（1 始まり）を決める（AG-05、DF-16。T66）
nonisolated enum AgentSelectionLines {
    /// エディタの選択（UTF-16）の行。選択がなければ nil（ファイル全体）。選択の終わりが行の先頭なら、その行は含めない
    static func lines(of selection: NSRange, in lineIndex: LineIndex) -> ClosedRange<Int>? {
        guard selection.length > 0, selection.location != NSNotFound else { return nil }
        let first = lineIndex.line(containing: selection.location)
        let last = lineIndex.line(containing: max(selection.location, NSMaxRange(selection) - 1))
        return (first + 1)...(last + 1)
    }

    /// 差分の文字の選択にかかる表の行。選択の終わりが行の先頭なら、その行は含めない。空の選択なら nil
    static func tableRows(of selection: DiffTextSelection) -> ClosedRange<Int>? {
        guard !selection.isEmpty else { return nil }
        let rows = selection.rows
        if selection.end.offset == 0, rows.upperBound > rows.lowerBound {
            return rows.lowerBound...(rows.upperBound - 1)
        }
        return rows
    }

    /// 差分の選択した行の、新しい側の行。新しい側の行がなければ nil（ファイル全体）
    static func lines(ofNewSideOf rows: [DiffRow]) -> ClosedRange<Int>? {
        let numbers = rows.compactMap { row -> Int? in
            switch row {
            case .context(_, let new), .added(let new): new
            case .pair(_, let new): new
            case .fileHeader, .collapsed, .hunkHeader, .removed, .comment: nil
            }
        }
        guard let first = numbers.min(), let last = numbers.max() else { return nil }
        return (first + 1)...(last + 1)
    }
}
