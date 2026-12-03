import Foundation

/// 往復できない文書（`roundTripsExactly` が false）で、触れていない行の元のバイト列を保つための追跡（設計書 8.1）。
///
/// 基準のバイト列は、読み込んだか直前に保存した内容である。Shift_JIS と EUC-JP だけが対象で、
/// どちらも CR と LF のバイトは改行にしか現れないので、基準のバイト列を CR と LF で分けた n 行目が、
/// 基準の時点の本文の n 行目に当たる。
struct LinePreservation: Sendable {
    /// 基準のバイト列（BOM なし）
    var base: Data
    /// 現在の各行が基準の何行目に当たるか。触れた行は `touched`
    var sources: [Int32]

    static let touched: Int32 = -1

    /// 基準の時点の本文の全行が触れていない状態
    init(base: Data, lineCount: Int) {
        self.base = base
        sources = (0..<Int32(lineCount)).map { $0 }
    }

    /// `LineIndex` の差し替えの結果を反映する
    mutating func apply(_ replacement: LineIndex.LineReplacement) {
        var replaced = [Int32](repeating: Self.touched, count: replacement.newLastLine - replacement.firstLine + 1)
        if replacement.keepsFirstLine {
            replaced[0] = sources[replacement.firstLine]
        }
        if replacement.keepsLastLine {
            assert(replaced.count > 1 || !replacement.keepsFirstLine, "1 行に 2 つの行が対応した")
            replaced[replaced.count - 1] = sources[replacement.oldLastLine]
        }
        sources.replaceSubrange(replacement.firstLine...replacement.oldLastLine, with: replaced)
    }

    /// 基準のバイト列の各行の終わり（改行を含む）。最後の要素はバイト数
    static func lineEnds(of bytes: Data) -> [Int] {
        var ends: [Int] = []
        bytes.withUnsafeBytes { buffer in
            var index = 0
            while index < buffer.count {
                let byte = buffer[index]
                index += 1
                if byte == 0x0D {
                    if index < buffer.count, buffer[index] == 0x0A { index += 1 }
                    ends.append(index)
                } else if byte == 0x0A {
                    ends.append(index)
                }
            }
        }
        ends.append(bytes.count)
        return ends
    }
}

/// 保存のためにメインアクターで取る、文書の写し（設計書 8.1）。`TextDocument.makeSaveSnapshot()` で作る。
public struct TextSaveSnapshot: Sendable {
    /// 写しを取ったときの本文
    public let text: String
    /// 保存に使う形式
    public let format: TextFormat
    let id: UInt64
    let lineIndex: LineIndex
    let preservation: LinePreservation?
    /// 写しを取ったときの変更の回数（保存が成功したら保存時点になる）
    let changeCount: Int
    /// 写しを取ったときのバッファの変化の通し番号
    let contentRevision: UInt64
    /// 写しが、開いている最上位のアンドゥのグループの中の変化を含む（グループが閉じたときに回数に入る）
    let includesOpenGroupEdits: Bool

    /// 保存のバイト列を作る。投げるのは `CancellationError` だけ。
    ///
    /// 往復できる文書は全体を `format` で符号化する。往復できない文書は、触れていない行に基準のバイト列を
    /// そのまま使い、触れた行だけを符号化する。表せない文字の検出も触れた行だけが対象で、範囲は文書全体での UTF-16 範囲。
    @concurrent
    public func encode() async throws -> TextEncodingResult {
        try encodeSynchronously()
    }

    func encodeSynchronously() throws -> TextEncodingResult {
        guard let preservation else {
            return try format.encodeSynchronously(text, checkingCancellation: true)
        }
        guard let encoding = format.encoding.foundationEncoding, !format.hasByteOrderMark else {
            preconditionFailure("行の追跡は BOM のない Shift_JIS と EUC-JP だけが持つ")
        }
        try Task.checkCancellation()
        let baseEnds = LinePreservation.lineEnds(of: preservation.base)
        let units = Array(text.utf16)
        let sources = preservation.sources
        var output = Data()
        output.reserveCapacity(preservation.base.count)
        var unrepresentable: [Range<Int>] = []

        var line = 0
        while line < sources.count {
            if line & 0xFFF == 0 { try Task.checkCancellation() }
            let source = Int(sources[line])
            if source >= 0 {
                // 触れていない行: 基準のバイト列をそのまま
                let start = source == 0 ? 0 : baseEnds[source - 1]
                output.append(preservation.base[preservation.base.startIndex + start..<preservation.base.startIndex + baseEnds[source]])
                line += 1
                continue
            }
            // 触れた行が続く範囲をまとめて符号化する
            var end = line + 1
            while end < sources.count, sources[end] < 0 { end += 1 }
            let range = lineIndex.lineStart(line)..<lineIndex.rangeIncludingLineEnding(ofLine: end - 1).upperBound
            let run = String(decoding: units[range], as: UTF16.self)
            if let encoded = run.data(using: encoding, allowLossyConversion: false) {
                output.append(encoded)
            } else {
                let ranges = try TextFormat.unrepresentableRanges(in: run, encoding: encoding, checkingCancellation: true)
                unrepresentable += ranges.map { ($0.lowerBound + range.lowerBound)..<($0.upperBound + range.lowerBound) }
            }
            line = end
        }
        try Task.checkCancellation()
        return unrepresentable.isEmpty ? .encoded(output) : .unrepresentable(unrepresentable)
    }
}
