import Foundation

/// あいまい一致の文字の扱い（設計 2.5）。
///
/// 比べる単位は、NFC にそろえた UTF-16 の符号単位である。macOS のファイル名は NFC と NFD が混在しうる（設計 3.5）ので、
/// 検索語と候補の両方を NFC にしてから比べる。NFC にした文字列の UTF-16 の位置は、表示する文字列（NFC）と
/// AppKit の `NSRange` の位置にそのまま対応する。大文字小文字は 1 単位ずつ小文字にそろえて比べ（`fold`）、
/// 長さを変えない。そろえるのは ASCII、ラテン文字・ギリシャ文字・キリル文字（U+0590 未満）、全角の英字だけで、
/// ほかの文字（かな、漢字など）はそのまま比べる。
enum FuzzyText {
    /// `text` を NFC にした UTF-16。ASCII だけなら正規化を省く
    static func nfcUnits(_ text: String) -> [UInt16] {
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            return Array(text.utf16)
        }
        return Array(text.precomposedStringWithCanonicalMapping.utf16)
    }

    /// 大文字小文字をそろえた 1 単位（長さを変えない）
    @inline(__always)
    static func fold(_ unit: UInt16) -> UInt16 {
        if unit < 0x80 {
            return unit &- 0x41 < 26 ? unit | 0x20 : unit
        }
        if unit < tableLimit {
            return lowercaseTable[Int(unit)]
        }
        if unit &- 0xFF21 < 26 {   // 全角の A〜Z
            return unit &+ 0x20
        }
        return unit
    }

    /// `unit` が大文字か（そろえると変わる）
    @inline(__always)
    static func isUppercase(_ unit: UInt16) -> Bool {
        fold(unit) != unit
    }

    /// ASCII の小文字か
    @inline(__always)
    static func isLowercaseASCII(_ unit: UInt16) -> Bool {
        unit &- 0x61 < 26
    }

    /// ASCII の数字か
    @inline(__always)
    static func isDigit(_ unit: UInt16) -> Bool {
        unit &- 0x30 < 10
    }

    /// 区切りの文字（直後を語の始まりとして扱う）。`/` は別に扱う
    @inline(__always)
    static func isDelimiter(_ unit: UInt16) -> Bool {
        unit == 0x5F || unit == 0x2D || unit == 0x2E || unit == 0x20   // _ - . 空白
    }

    static let slash: UInt16 = 0x2F

    private static let tableLimit: UInt16 = 0x0590

    /// U+0590 未満の小文字への対応。小文字が 1 単位にならない文字（İ など）はそのまま
    private static let lowercaseTable: [UInt16] = (0..<Int(tableLimit)).map { value in
        let unit = UInt16(value)
        guard let scalar = Unicode.Scalar(unit) else { return unit }
        let lower = scalar.properties.lowercaseMapping.utf16
        guard lower.count == 1, let first = lower.first else { return unit }
        return first
    }
}

/// 検索語（設計 2.5）。前後の空白を除き、NFC にした UTF-16 と、大文字小文字をそろえたものを持つ
public struct FuzzyQuery: Sendable, Hashable {
    /// NFC にした検索語
    let original: [UInt16]
    /// `original` の大文字小文字をそろえたもの
    let folded: [UInt16]

    /// 空白だけか空なら nil
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        original = FuzzyText.nfcUnits(trimmed)
        folded = original.map(FuzzyText.fold)
    }

    /// 検索語の長さ（UTF-16）
    public var count: Int { original.count }
}

/// あいまい一致と順位付け（設計 2.5）。純粋関数で、状態を持たない（作業用の領域だけを呼び出し側から受け取る）。
///
/// 一致は、検索語の文字が候補に同じ順で現れること（部分列）。点は、一致の並べ方のうち最も高いものを動的計画法で求める。
/// - 1 文字の一致に `matchScore`
/// - 直前の文字も一致していれば（連続）`consecutiveBonus`
/// - 一致した文字が語の始まりなら、その種類の点。先頭と `/` の直後は `boundaryBonus`、`_`・`-`・`.`・空白の直後は
///   `delimiterBonus`、小文字の後の大文字と、数字でない文字の後の数字は `camelBonus`。検索語の最初の文字では 2 倍
/// - 一致の間の飛ばした文字は、飛ばし始めに `gapStart`、続く 1 文字ごとに `gapExtension` を引く。最初の一致より前は引かない
/// - 大文字小文字が検索語と同じなら `exactCaseBonus`（同じ点のときの順を決める程度）
enum FuzzyMatcher {
    static let matchScore: Int32 = 16
    static let consecutiveBonus: Int32 = 8
    static let boundaryBonus: Int32 = 8
    static let delimiterBonus: Int32 = 7
    static let camelBonus: Int32 = 6
    static let firstCharacterMultiplier: Int32 = 2
    static let gapStart: Int32 = 3
    static let gapExtension: Int32 = 1
    static let exactCaseBonus: Int32 = 1

    /// 動的計画法の表の大きさの上限（検索語の長さ × 候補の長さ）。超えたら左から貪欲に並べた一致の点を使う
    static let maximumCells = 1 << 18

    /// 一致しないことを表す値。数千を引いても桁あふれしない
    private static let impossible: Int32 = Int32.min / 4

    /// 作業用の領域。検索の Task ごとに 1 つ持ち、候補をまたいで使い回す
    struct Scratch {
        var folded: [UInt16] = []
        var bonus: [Int32] = []
        var table: [Int32] = []
        var path: [UInt16] = []

        init() {}
    }

    /// 一致の結果
    struct Alignment: Equatable {
        var score: Int
        /// 一致した候補の位置（UTF-16。昇順）。点だけを求めたときは空
        var positions: [Int]
    }

    /// `query`（そろえたもの）が `candidate` の部分列か。大文字小文字はそろえて比べる
    static func isSubsequence(_ query: [UInt16], of candidate: [UInt16]) -> Bool {
        var index = 0
        let count = query.count
        guard count > 0 else { return true }
        for unit in candidate where FuzzyText.fold(unit) == query[index] {
            index += 1
            if index == count { return true }
        }
        return false
    }

    /// `candidate` の中での最も高い一致。一致しなければ nil
    static func align(_ query: FuzzyQuery, in candidate: [UInt16], wantsPositions: Bool, scratch: inout Scratch) -> Alignment? {
        let m = query.folded.count
        let n = candidate.count
        guard m > 0, m <= n else { return nil }
        prepare(candidate, scratch: &scratch)
        if m * n > maximumCells {
            return greedyAlignment(query, in: candidate, scratch: scratch)
        }
        if scratch.table.count < m * n {
            scratch.table = [Int32](repeating: 0, count: m * n)
        }
        return computeAlignment(query, candidate, m: m, n: n, wantsPositions: wantsPositions, scratch: &scratch)
    }

    /// 候補の大文字小文字をそろえたものと、位置ごとの語の始まりの点を作業用の領域に作る
    private static func prepare(_ candidate: [UInt16], scratch: inout Scratch) {
        scratch.folded.removeAll(keepingCapacity: true)
        scratch.bonus.removeAll(keepingCapacity: true)
        var previous: UInt16? = nil
        for unit in candidate {
            scratch.folded.append(FuzzyText.fold(unit))
            scratch.bonus.append(bonus(after: previous, at: unit))
            previous = unit
        }
    }

    /// `previous` の次の `unit` が語の始まりなら、その点
    @inline(__always)
    static func bonus(after previous: UInt16?, at unit: UInt16) -> Int32 {
        guard let previous else { return boundaryBonus }
        if previous == FuzzyText.slash { return boundaryBonus }
        if FuzzyText.isDelimiter(previous) { return delimiterBonus }
        if FuzzyText.isLowercaseASCII(previous) && FuzzyText.isUppercase(unit) { return camelBonus }
        if !FuzzyText.isDigit(previous) && FuzzyText.isDigit(unit) { return camelBonus }
        return 0
    }

    private static func computeAlignment(
        _ query: FuzzyQuery, _ candidate: [UInt16], m: Int, n: Int, wantsPositions: Bool, scratch: inout Scratch
    ) -> Alignment? {
        let impossible = impossible
        let threshold = impossible / 2
        let best: (score: Int32, column: Int)? = query.folded.withUnsafeBufferPointer { q in
            query.original.withUnsafeBufferPointer { qOriginal in
                candidate.withUnsafeBufferPointer { cOriginal in
                    scratch.folded.withUnsafeBufferPointer { c in
                        scratch.bonus.withUnsafeBufferPointer { bonus in
                            scratch.table.withUnsafeMutableBufferPointer { table in
                                // 1 行目（検索語の最初の文字）
                                let first = q[0]
                                for j in 0..<n {
                                    if c[j] == first {
                                        var value = matchScore + bonus[j] * firstCharacterMultiplier
                                        if qOriginal[0] == cOriginal[j] { value += exactCaseBonus }
                                        table[j] = value
                                    } else {
                                        table[j] = impossible
                                    }
                                }
                                // 2 行目以降
                                for i in stride(from: 1, to: m, by: 1) {
                                    let row = i * n
                                    let previousRow = row - n
                                    let target = q[i]
                                    // 飛ばしを挟んで前の行から来る最良の値（位置 j - 2 以前で終わったもの）
                                    var gapBest = impossible
                                    for j in 0..<n {
                                        if j >= 2 {
                                            let candidateValue = table[previousRow + j - 2]
                                            let fromNew = candidateValue < threshold ? impossible : candidateValue - gapStart
                                            gapBest = max(gapBest - gapExtension, fromNew)
                                        }
                                        guard j >= i, c[j] == target else {
                                            table[row + j] = impossible
                                            continue
                                        }
                                        var reach = gapBest
                                        let diagonal = table[previousRow + j - 1]
                                        if diagonal >= threshold {
                                            reach = max(reach, diagonal + consecutiveBonus)
                                        }
                                        guard reach >= threshold else {
                                            table[row + j] = impossible
                                            continue
                                        }
                                        var value = reach + matchScore + bonus[j]
                                        if qOriginal[i] == cOriginal[j] { value += exactCaseBonus }
                                        table[row + j] = value
                                    }
                                }
                                // 最後の行の最大（同じ点なら左）
                                let lastRow = (m - 1) * n
                                var bestScore = impossible
                                var bestColumn = -1
                                for j in 0..<n where table[lastRow + j] > bestScore {
                                    bestScore = table[lastRow + j]
                                    bestColumn = j
                                }
                                return bestColumn < 0 || bestScore < threshold ? nil : (bestScore, bestColumn)
                            }
                        }
                    }
                }
            }
        }
        guard let best else { return nil }
        guard wantsPositions else { return Alignment(score: Int(best.score), positions: []) }
        return Alignment(score: Int(best.score), positions: backtrack(query, candidate, m: m, n: n, lastColumn: best.column, scratch: scratch))
    }

    /// 表をたどって、一致した位置を求める
    private static func backtrack(_ query: FuzzyQuery, _ candidate: [UInt16], m: Int, n: Int, lastColumn: Int, scratch: Scratch) -> [Int] {
        let threshold = impossible / 2
        var positions = [Int](repeating: 0, count: m)
        var j = lastColumn
        positions[m - 1] = j
        var i = m - 1
        while i > 0 {
            let row = i * n
            let previousRow = row - n
            var gained = matchScore + scratch.bonus[j]
            if query.original[i] == candidate[j] { gained += exactCaseBonus }
            let reach = scratch.table[row + j] - gained
            let diagonal = scratch.table[previousRow + j - 1]
            if diagonal >= threshold, diagonal + consecutiveBonus == reach {
                j -= 1
            } else {
                // 飛ばしを挟んだ位置のうち、値が合うもの（右から探す）
                var k = j - 2
                while k >= i - 1 {
                    let value = scratch.table[previousRow + k]
                    if value >= threshold, value - gapStart - gapExtension * Int32(j - 2 - k) == reach {
                        break
                    }
                    k -= 1
                }
                j = max(k, i - 1)
            }
            i -= 1
            positions[i] = j
        }
        return positions
    }

    /// 表が大きすぎるときの一致。左から貪欲に並べ、その並びの点を返す
    private static func greedyAlignment(_ query: FuzzyQuery, in candidate: [UInt16], scratch: Scratch) -> Alignment? {
        var positions: [Int] = []
        positions.reserveCapacity(query.folded.count)
        var index = 0
        for (j, unit) in scratch.folded.enumerated() where index < query.folded.count && unit == query.folded[index] {
            positions.append(j)
            index += 1
        }
        guard index == query.folded.count else { return nil }
        return Alignment(score: Int(score(of: positions, query: query, candidate: candidate, bonus: scratch.bonus)), positions: positions)
    }

    /// 決まった並びの点（上の規則と同じ数え方）
    static func score(of positions: [Int], query: FuzzyQuery, candidate: [UInt16], bonus: [Int32]) -> Int32 {
        var total: Int32 = 0
        for (i, j) in positions.enumerated() {
            total += matchScore + (i == 0 ? bonus[j] * firstCharacterMultiplier : bonus[j])
            if query.original[i] == candidate[j] { total += exactCaseBonus }
            if i > 0 {
                let gap = j - positions[i - 1] - 1
                total += gap == 0 ? consecutiveBonus : -(gapStart + gapExtension * Int32(gap - 1))
            }
        }
        return total
    }
}
