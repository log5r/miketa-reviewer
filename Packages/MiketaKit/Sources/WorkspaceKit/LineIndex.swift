/// 行頭オフセットの表（設計書 8.1）。
///
/// 位置はすべて UTF-16 単位（NSString、NSTextStorage と同じ）。CR、LF、CRLF のどれも行の区切りとして扱い、
/// CRLF は 1 つの区切りにする。改行で終わる文書は、最後に空の行を 1 つ持つ（`"a\n"` は 2 行）。
///
/// 構造は行頭オフセットの配列と、各行の終わりの改行コードの配列である。行の検索は二分探索（O(log n)）、
/// 編集による更新は、編集範囲の前後の改行だけを数え直して差し替え、後ろの行頭を一律にずらす（O(行数)。
/// ずらすのは整数の加算だけなので、10 万行でも 1 回の編集で数十マイクロ秒程度）。
public struct LineIndex: Sendable, Hashable {
    /// 各行の先頭のオフセット。`lineStarts[0]` は常に 0。要素数は行数
    private var lineStarts: [Int]
    /// 各行の終わりの改行コード。要素数は行数 − 1（最後の行は改行で終わらない）
    private var lineEndings: [LineEnding]
    /// 文書全体の長さ（UTF-16 単位）
    public private(set) var utf16Length: Int
    /// 改行コードごとの数
    public private(set) var lineEndingStatistics: LineEndingStatistics

    /// 空の文書の表
    public init() {
        lineStarts = [0]
        lineEndings = []
        utf16Length = 0
        lineEndingStatistics = LineEndingStatistics()
    }

    /// 文字列全体を走査して表を作る。O(n) なので、大きな文書では `TextFileDecoder` の中
    /// （メインアクターの外）で作ったものを使い、以後は `replace(_:with:)` で差分を反映する。
    public init(_ text: String) {
        // キャンセルを確かめないので投げない
        try! self.init(text, checkingCancellation: false)
    }

    init(_ text: String, checkingCancellation: Bool) throws {
        var scanner = LineBreakScanner(position: 0)
        let scannedUTF8: Void? = try text.utf8.withContiguousStorageIfAvailable { bytes in
            for (index, byte) in bytes.enumerated() {
                if checkingCancellation, index & 0xFFFFF == 0 { try Task.checkCancellation() }
                switch byte {
                case 0..<0x80: scanner.consume(UInt16(byte))
                case 0xF0...: scanner.skip(2)    // 4 バイトの列は UTF-16 でサロゲートペア
                case 0xC0...: scanner.skip(1)    // 2〜3 バイトの列の先頭
                default: break                   // 継続バイト
                }
            }
        }
        if scannedUTF8 == nil {
            for (index, unit) in text.utf16.enumerated() {
                if checkingCancellation, index & 0xFFFFF == 0 { try Task.checkCancellation() }
                scanner.consume(unit)
            }
        }
        scanner.finish()
        lineStarts = [0] + scanner.ends
        lineEndings = scanner.kinds
        utf16Length = scanner.position
        lineEndingStatistics = scanner.statistics
    }

    // MARK: - 検索

    /// 行数（1 以上）
    public var lineCount: Int { lineStarts.count }

    /// 行の先頭のオフセット
    public func lineStart(_ line: Int) -> Int {
        lineStarts[line]
    }

    /// 行の内容の範囲（改行を含まない）
    public func range(ofLine line: Int) -> Range<Int> {
        let start = lineStarts[line]
        guard line < lineEndings.count else { return start..<utf16Length }
        return start..<(lineStarts[line + 1] - lineEndings[line].utf16Length)
    }

    /// 行の範囲（終わりの改行を含む）
    public func rangeIncludingLineEnding(ofLine line: Int) -> Range<Int> {
        lineStarts[line]..<(line + 1 < lineStarts.count ? lineStarts[line + 1] : utf16Length)
    }

    /// 行の終わりの改行コード。最後の行は nil
    public func lineEnding(ofLine line: Int) -> LineEnding? {
        line < lineEndings.count ? lineEndings[line] : nil
    }

    /// オフセットを含む行（0 始まり）。`offset` は `0...utf16Length`。
    /// 改行の途中（CRLF の CR と LF の間）はその改行の行に属する。文書の末尾は最後の行に属する。
    public func line(containing offset: Int) -> Int {
        precondition((0...utf16Length).contains(offset), "オフセットが文書の外にある")
        // lineStarts[i] <= offset となる最大の i
        var low = 0
        var high = lineStarts.count
        while high - low > 1 {
            let mid = (low + high) / 2
            if lineStarts[mid] <= offset { low = mid } else { high = mid }
        }
        return low
    }

    // MARK: - 差分の更新

    /// 範囲 `range`（更新前の文書での UTF-16 範囲）を `replacement` に置き換えた後の表にする。
    public mutating func replace(_ range: Range<Int>, with replacement: String) {
        replace(range, withUTF16: Array(replacement.utf16))
    }

    /// 範囲 `range`（更新前の文書での UTF-16 範囲）を `units` に置き換えた後の表にする。
    ///
    /// 改行は CR と LF からなり、すべての CR と LF はどれかの改行に属するので、表だけから編集範囲の
    /// 前後の CR と LF の位置が分かる。編集範囲に 1 文字でも接する改行を取り除き、それらがあった範囲と
    /// 挿入した内容を合わせた窓を走査し直す（CR の直後への LF の挿入で CRLF になる場合や、
    /// CRLF の間への挿入・削除を含む）。窓の外の文字とは CRLF にまとまらないことが、元の表の整合から言える。
    public mutating func replace(_ range: Range<Int>, withUTF16 units: [UInt16]) {
        applyReplacement(range, units: units)
    }

    /// 編集で差し替えた行。更新前の行 `firstLine...oldLastLine` が、更新後の行 `firstLine...newLastLine` になった。
    /// 範囲の外の行は、内容も改行もそのまま（行番号だけがずれる）。
    struct LineReplacement: Equatable {
        var firstLine: Int
        var oldLastLine: Int
        var newLastLine: Int
        /// 更新前の `firstLine` 行が、内容と改行をそのまま保って更新後の `firstLine` 行になった
        var keepsFirstLine: Bool
        /// 更新前の `oldLastLine` 行が、内容と改行をそのまま保って更新後の `newLastLine` 行になった
        var keepsLastLine: Bool
    }

    @discardableResult
    mutating func applyReplacement(_ range: Range<Int>, units: [UInt16]) -> LineReplacement {
        precondition(range.lowerBound >= 0 && range.upperBound <= utf16Length, "範囲が文書の外にある")
        let editStart = range.lowerBound
        let editEnd = range.upperBound
        let delta = units.count - range.count

        // 範囲 [editStart − 1, editEnd + 1) に重なる改行（番号 first..<last）を求める。
        // 改行 t の範囲は [lineStarts[t + 1] − 長さ, lineStarts[t + 1])
        let first = firstLineStart(atOrAfter: editStart) - 1
        var last = first
        while last < lineEndings.count, lineStarts[last + 1] - lineEndings[last].utf16Length <= editEnd {
            last += 1
        }

        // 窓（更新前の座標で [windowStart, windowEnd)）
        let windowStart = first < last ? min(editStart, lineStarts[first + 1] - lineEndings[first].utf16Length) : editStart
        let windowEnd = first < last ? max(editEnd, lineStarts[last]) : editEnd

        // 窓のうち編集範囲の外の部分の文字。CR と LF 以外は 0 で表す
        var prefix = [UInt16](repeating: 0, count: editStart - windowStart)
        var suffix = [UInt16](repeating: 0, count: windowEnd - editEnd)
        func mark(_ position: Int, _ unit: UInt16) {
            if position < editStart {
                prefix[position - windowStart] = unit
            } else if position >= editEnd {
                suffix[position - editEnd] = unit
            }
        }
        var removed = LineEndingStatistics()
        for t in first..<last {
            let ending = lineEndings[t]
            let start = lineStarts[t + 1] - ending.utf16Length
            switch ending {
            case .lf: mark(start, Self.lf)
            case .cr: mark(start, Self.cr)
            case .crlf:
                mark(start, Self.cr)
                mark(start + 1, Self.lf)
            }
            removed.add(ending)
        }

        // 窓を新しい座標で走査し直す
        var scanner = LineBreakScanner(position: windowStart)
        for unit in prefix { scanner.consume(unit) }
        for unit in units { scanner.consume(unit) }
        for unit in suffix { scanner.consume(unit) }
        scanner.finish()

        // 窓の両端の行がそのまま残ったか。
        // 先頭の行: 編集範囲より前で終わり、更新後も同じ位置で同じ改行で終わる（CR と挿入した LF がまとまらない）
        let keepsFirstLine = first < lineEndings.count
            && lineStarts[first + 1] <= editStart
            && scanner.ends.first == lineStarts[first + 1]
            && scanner.kinds.first == lineEndings[first]
        // 末尾の行: 編集範囲より後から始まり、更新後もその位置が行頭である。改行は窓の外なので変わらない
        let keepsLastLine = lineStarts[last] >= editEnd
            && scanner.ends.last == lineStarts[last] + delta
        let replacement = LineReplacement(
            firstLine: first,
            oldLastLine: last,
            newLastLine: first + scanner.ends.count,
            keepsFirstLine: keepsFirstLine,
            keepsLastLine: keepsLastLine
        )

        lineStarts.replaceSubrange((first + 1)..<(last + 1), with: scanner.ends)
        lineEndings.replaceSubrange(first..<last, with: scanner.kinds)
        if delta != 0 {
            lineStarts.withUnsafeMutableBufferPointer { starts in
                for index in (first + 1 + scanner.ends.count)..<starts.count {
                    starts[index] += delta
                }
            }
        }
        for ending in LineEnding.allCases {
            lineEndingStatistics.add(ending, scanner.statistics.count(of: ending) - removed.count(of: ending))
        }
        utf16Length += delta
        return replacement
    }

    /// `lineStarts[j] >= offset` となる最小の j（1 以上）。なければ `lineStarts.count`
    private func firstLineStart(atOrAfter offset: Int) -> Int {
        var low = 1
        var high = lineStarts.count
        while low < high {
            let mid = (low + high) / 2
            if lineStarts[mid] >= offset { high = mid } else { low = mid + 1 }
        }
        return low
    }

    static let lf: UInt16 = 0x0A
    static let cr: UInt16 = 0x0D
}

/// UTF-16 の単位の列から改行を拾う。CR の後に LF が来るかを 1 単位だけ先読みする。
private struct LineBreakScanner {
    /// 次に読む単位の位置
    var position: Int
    var pendingCR = false
    /// 見つけた改行の終わり（次の行の先頭）
    var ends: [Int] = []
    var kinds: [LineEnding] = []
    var statistics = LineEndingStatistics()

    mutating func consume(_ unit: UInt16) {
        if pendingCR {
            pendingCR = false
            if unit == LineIndex.lf {
                record(end: position + 1, .crlf)
                position += 1
                return
            }
            record(end: position, .cr)
        }
        if unit == LineIndex.cr {
            pendingCR = true
        } else if unit == LineIndex.lf {
            record(end: position + 1, .lf)
        }
        position += 1
    }

    /// CR と LF 以外の単位を `count` 個読み飛ばす
    mutating func skip(_ count: Int) {
        if pendingCR {
            pendingCR = false
            record(end: position, .cr)
        }
        position += count
    }

    mutating func finish() {
        if pendingCR {
            pendingCR = false
            record(end: position, .cr)
        }
    }

    private mutating func record(end: Int, _ kind: LineEnding) {
        ends.append(end)
        kinds.append(kind)
        statistics.add(kind)
    }
}
