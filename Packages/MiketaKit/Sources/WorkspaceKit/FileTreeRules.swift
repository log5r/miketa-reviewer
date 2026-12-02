import Foundation

/// ファイルツリーの表示対象の規則（仕様 FT-01、設計 2.5）。規則はここの 1 か所にまとめる。
///
/// 既定は、ドットファイルを表示し、`.git` という名前のディレクトリと `.DS_Store` を表示しない。どの階層でも同じ。
/// 表示の切り替え（FT-10）は、この型に項目を足して後から入れる。
public struct FileTreeFilter: Sendable, Hashable {
    /// 表示しない名前（種類を問わない）
    static let hiddenNames: Set<String> = [".DS_Store"]
    /// ディレクトリのときだけ表示しない名前
    static let hiddenDirectoryNames: Set<String> = [FileEventClassifier.gitDirectoryName]

    public init() {}

    /// 既定の規則（FT-01）
    public static let `default` = FileTreeFilter()

    /// `entry` をツリーに出すか
    public func includes(_ entry: FileEntry) -> Bool {
        let name = entry.name
        if Self.hiddenNames.contains(name) { return false }
        if entry.kind == .directory, Self.hiddenDirectoryNames.contains(name) { return false }
        return true
    }
}

/// ファイルツリーの並び順（設計 2.5）。比較はここの 1 か所で行う。
///
/// Finder の既定と同じく、フォルダとファイルを分けずに名前を `localizedStandardCompare` で比べる
/// （大文字小文字を区別せず、数字は数として比べる）。等しいときは文字列の比較、それでも等しければ
/// UTF-8 のバイト列で決め、全順序にする。結果は現在のロケールに依存する。
public enum FileTreeOrdering {
    public static func areInIncreasingOrder(_ lhs: String, _ rhs: String) -> Bool {
        switch lhs.localizedStandardCompare(rhs) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame:
            if lhs < rhs { return true }
            if rhs < lhs { return false }
            return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }

    /// `entries` を並べる。`previousNames` は同じ階層の前回の並び（この関数の前回の結果）で、
    /// 残った名前はその順序のまま使い、新しい名前だけを並べ替えて二分探索で差し込む。
    ///
    /// 戻り値の `previousIndices[i]` は、`entries[i]` と同じ名前の `previousNames` の添字（なければ nil）。
    static func arrange(_ entries: [FileEntry], previousNames: [String]) throws -> ArrangedEntries {
        try Task.checkCancellation()
        if previousNames.isEmpty {
            let sorted = entries.sorted { areInIncreasingOrder($0.name, $1.name) }
            try Task.checkCancellation()
            return ArrangedEntries(
                entries: sorted,
                previousIndices: Array(repeating: nil, count: sorted.count),
                names: sorted.map(\.name)
            )
        }

        var previousIndexByName: [String: Int] = [:]
        previousIndexByName.reserveCapacity(previousNames.count)
        for (index, name) in previousNames.enumerated() {
            previousIndexByName[name] = index
        }
        var retainedSlots = [FileEntry?](repeating: nil, count: previousNames.count)
        var added: [FileEntry] = []
        for entry in entries {
            if let index = previousIndexByName[entry.name] {
                retainedSlots[index] = entry
            } else {
                added.append(entry)
            }
        }
        try Task.checkCancellation()

        // 残ったものは前回の順のまま
        var retained: [(previousIndex: Int, entry: FileEntry)] = []
        retained.reserveCapacity(entries.count - added.count)
        for (index, slot) in retainedSlots.enumerated() {
            if let entry = slot { retained.append((index, entry)) }
        }
        added.sort { areInIncreasingOrder($0.name, $1.name) }
        try Task.checkCancellation()

        var result: [FileEntry] = []
        var previousIndices: [Int?] = []
        result.reserveCapacity(retained.count + added.count)
        previousIndices.reserveCapacity(retained.count + added.count)
        var next = 0   // retained の次に写す位置
        for entry in added {
            // 新しい名前より前に来る残った項目の数（added は昇順なので、探す範囲は前回の位置から）
            var low = next
            var high = retained.count
            while low < high {
                let middle = (low + high) / 2
                if areInIncreasingOrder(retained[middle].entry.name, entry.name) {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            while next < low {
                result.append(retained[next].entry)
                previousIndices.append(retained[next].previousIndex)
                next += 1
            }
            result.append(entry)
            previousIndices.append(nil)
        }
        while next < retained.count {
            result.append(retained[next].entry)
            previousIndices.append(retained[next].previousIndex)
            next += 1
        }
        return ArrangedEntries(entries: result, previousIndices: previousIndices, names: result.map(\.name))
    }
}

/// 並べた一覧と、前回の並びとの対応
struct ArrangedEntries: Sendable {
    var entries: [FileEntry]
    /// `entries[i]` と同じ名前の、前回の並びの添字（なければ nil）
    var previousIndices: [Int?]
    /// `entries` の名前（次の読み直しで前回の並びとして使う）
    var names: [String]
}
