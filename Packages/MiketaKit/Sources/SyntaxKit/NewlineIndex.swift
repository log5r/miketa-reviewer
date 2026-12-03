import SwiftTreeSitter

/// LF の位置の表。tree-sitter の位置（行と列）を UTF-16 の位置から求めるために使う。
///
/// tree-sitter は LF（U+000A）だけを行の区切りとして数え、列はその行の先頭からのバイト数にする。
/// UTF-16LE で渡すので、バイト数は UTF-16 単位の 2 倍になる。CR だけの改行は行を変えない
/// （エディタの `LineIndex` とは数え方が違うが、tree-sitter に渡す位置はこの数え方に合わせる）。
struct NewlineIndex: Sendable, Hashable {
    /// LF の位置（UTF-16 単位、昇順）
    private(set) var offsets: [Int]

    /// `units` から LF を探して表を作る。
    init<Units: Sequence<UInt16>>(units: Units, startingAt start: Int = 0) {
        var offsets: [Int] = []
        var position = start
        for unit in units {
            if unit == 0x0A { offsets.append(position) }
            position += 1
        }
        self.offsets = offsets
    }

    /// `offset` の位置の、tree-sitter の行と列（列はバイト単位）
    func point(at offset: Int) -> Point {
        // offset より前にある LF の数が行
        var low = 0
        var high = offsets.count
        while low < high {
            let middle = (low + high) / 2
            if offsets[middle] < offset { low = middle + 1 } else { high = middle }
        }
        let lineStart = low == 0 ? 0 : offsets[low - 1] + 1
        return Point(row: low, column: (offset - lineStart) * 2)
    }

    /// `range` を、LF の位置が `inserted`（置き換えた後の文書での位置）である長さ `replacementLength` の
    /// 文字列で置き換えたときの表にする。
    mutating func replace(_ range: Range<Int>, replacementLength: Int, inserted: [Int]) {
        let delta = replacementLength - range.count
        let first = offsets.partitionIndex { $0 >= range.lowerBound }
        let last = offsets.partitionIndex { $0 >= range.upperBound }
        var updated = Array(offsets[..<first])
        updated.reserveCapacity(offsets.count - (last - first) + inserted.count)
        updated.append(contentsOf: inserted)
        updated.append(contentsOf: offsets[last...].lazy.map { $0 + delta })
        offsets = updated
    }
}

extension Array where Element == Int {
    /// 昇順の配列で、`predicate` が初めて真になる添字（二分探索）
    fileprivate func partitionIndex(where predicate: (Int) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
