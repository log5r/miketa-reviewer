import Foundation

/// ファイルの内容（バイト列）を判定して文字列にする（仕様 ED-05、ED-06、設計書 8.1）。
///
/// ファイルを読むのはホストで、ここは読んだ `Data` を受け取る。判定の順序:
/// 1. 空のファイルは BOM なしの UTF-8。
/// 2. BOM（UTF-8、UTF-16LE、UTF-16BE）があれば、そのエンコーディングとして厳密に復号する。
///    復号でき、先頭 4,000 単位に U+0000 を含まなければ、そのエンコーディング。そうでなければ 3 へ進む。
/// 3. 先頭 8,000 バイトに 0x00 があれば、BOM なしの UTF-16 かを調べ、そうでなければバイナリ。
///    BOM なしの UTF-16 とみなすのは、先頭 8,000 バイトの 0x00 がすべて奇数番目（LE）かすべて偶数番目（BE）にあって
///    その数が単位数の 1/4 以上（ASCII の文字が多い）、全体を厳密に復号でき、先頭 4,000 単位にタブ、LF、FF、CR
///    以外の C0 制御文字（U+0000 を含む）がないとき。日本語の文章が大半を占める BOM なしの UTF-16 はバイナリになる。
/// 4. 全体が正しい UTF-8 なら BOM なしの UTF-8（ASCII だけのファイルを含む）。
/// 5. Shift_JIS（CP932）と EUC-JP で復号を試す。書き戻して元のバイト列に戻る候補があれば、それだけに絞る。
///    候補が 2 つなら、日本語の文章らしさの点数（`japaneseScore`）が高いほう。同点なら Shift_JIS。
/// 6. どれでも復号できなければ `.undecodable`。
///
/// 0x00 によるバイナリの判定は git と同じ基準（先頭 8,000 バイト）にし、git の差分の扱いとそろえる。
public enum TextFileDecoder {
    /// バイナリの判定で 0x00 を探す範囲（バイト）
    static let binaryProbeLength = 8000

    /// 判定して復号し、行頭オフセットの表とインデントの種類を求める。投げるのは `CancellationError` だけ。
    @concurrent
    public static func decode(_ data: Data) async throws -> DecodedFile {
        try decodeSynchronously(data)
    }

    static func decodeSynchronously(_ data: Data) throws -> DecodedFile {
        try Task.checkCancellation()
        let detection = try detect(Array(data))
        guard case .text(var text, let format, let roundTrips) = detection else {
            return detection == .binary ? .binary : .undecodable
        }
        try Task.checkCancellation()
        // 以後の走査（行頭の表、インデント）と、アプリへの受け渡しを速くする
        text.makeContiguousUTF8()
        let lineIndex = try LineIndex(text, checkingCancellation: true)
        let indentation = try Indentation.detect(in: text, checkingCancellation: true)
        return .text(DecodedText(
            text: text,
            format: format,
            roundTripsExactly: roundTrips,
            lineIndex: lineIndex,
            indentation: indentation,
            // 往復できない文書だけが、触れていない行を書き戻すために元のバイト列を持つ
            originalContents: roundTrips ? nil : data
        ))
    }

    // MARK: - 判定

    enum Detection: Equatable {
        case text(String, TextFormat, roundTrips: Bool)
        case binary
        case undecodable
    }

    static func detect(_ bytes: [UInt8]) throws -> Detection {
        if bytes.isEmpty {
            return .text("", .utf8, roundTrips: true)
        }

        // 2. BOM
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            if let text = String(validating: bytes.dropFirst(3), as: UTF8.self),
               !containsNull(text.utf16.prefix(binaryProbeLength / 2)) {
                return .text(text, TextFormat(encoding: .utf8, hasByteOrderMark: true), roundTrips: true)
            }
        } else if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            let littleEndian = bytes[0] == 0xFF
            if let units = utf16Units(bytes.dropFirst(2), littleEndian: littleEndian),
               !containsNull(units.prefix(binaryProbeLength / 2)),
               let text = String(validating: units, as: UTF16.self) {
                let encoding: TextEncoding = littleEndian ? .utf16LittleEndian : .utf16BigEndian
                return .text(text, TextFormat(encoding: encoding, hasByteOrderMark: true), roundTrips: true)
            }
        }
        try Task.checkCancellation()

        // 3. 0x00 を含むもの: BOM なしの UTF-16 か、バイナリ
        let probe = bytes.prefix(binaryProbeLength)
        if probe.contains(0) {
            if let (text, encoding) = bomlessUTF16(bytes, probe: probe) {
                return .text(text, TextFormat(encoding: encoding), roundTrips: true)
            }
            return .binary
        }

        // 4. UTF-8
        if let text = String(validating: bytes, as: UTF8.self) {
            return .text(text, .utf8, roundTrips: true)
        }
        try Task.checkCancellation()

        // 5. Shift_JIS と EUC-JP
        struct Candidate {
            let encoding: TextEncoding
            let text: String
            let roundTrips: Bool
        }
        var candidates: [Candidate] = []
        for encoding in [TextEncoding.shiftJIS, .eucJP] {
            let foundationEncoding = encoding.foundationEncoding!
            guard let text = String(bytes: bytes, encoding: foundationEncoding) else { continue }
            let roundTrips = text.data(using: foundationEncoding, allowLossyConversion: false)
                .map { $0.elementsEqual(bytes) } ?? false
            candidates.append(Candidate(encoding: encoding, text: text, roundTrips: roundTrips))
            try Task.checkCancellation()
        }
        if candidates.contains(where: \.roundTrips) {
            candidates.removeAll { !$0.roundTrips }
        }
        guard var best = candidates.first else { return .undecodable }
        if candidates.count == 2 {
            // 同点なら先の候補（Shift_JIS）
            let second = candidates[1]
            if japaneseScore(second.text) > japaneseScore(best.text) { best = second }
        }
        return .text(best.text, TextFormat(encoding: best.encoding), roundTrips: best.roundTrips)
    }

    /// 日本語の文章らしさの点数。ASCII 以外の文字について、かな、漢字、全角の記号と英数字を +1、
    /// 半角カナと私用領域（Shift_JIS の外字など）を −1 として足す。
    /// 同じバイト列を Shift_JIS と EUC-JP で読んだ結果を比べるためのもので、EUC-JP のかなは
    /// Shift_JIS では半角カナの並びに、Shift_JIS のかなは EUC-JP では不正なバイト列になることを使う。
    static func japaneseScore(_ text: String) -> Int {
        var score = 0
        for scalar in text.unicodeScalars where !scalar.isASCII {
            switch scalar.value {
            case 0x3000...0x30FF,   // CJK の記号と句読点、ひらがな、カタカナ
                 0x4E00...0x9FFF,   // CJK 統合漢字
                 0xFF01...0xFF5E:   // 全角の ASCII
                score += 1
            case 0xFF61...0xFF9F,   // 半角カナ
                 0xE000...0xF8FF:   // 私用領域
                score -= 1
            default:
                break
            }
        }
        return score
    }

    // MARK: - UTF-16

    private static func containsNull(_ units: some Sequence<UInt16>) -> Bool {
        units.contains(0)
    }

    /// バイト列を UTF-16 の単位の列にする。長さが奇数なら nil
    private static func utf16Units(_ bytes: ArraySlice<UInt8>, littleEndian: Bool) -> [UInt16]? {
        guard bytes.count % 2 == 0 else { return nil }
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let first = UInt16(bytes[index])
            let second = UInt16(bytes[index + 1])
            units.append(littleEndian ? first | second << 8 : first << 8 | second)
            index += 2
        }
        return units
    }

    private static func bomlessUTF16(_ bytes: [UInt8], probe: ArraySlice<UInt8>) -> (String, TextEncoding)? {
        var zeroAtEven = 0
        var zeroAtOdd = 0
        for (offset, byte) in probe.enumerated() where byte == 0 {
            if offset % 2 == 0 { zeroAtEven += 1 } else { zeroAtOdd += 1 }
        }
        // 0x00 が片方の位置だけにあり、単位の 1/4 以上（ASCII の文字が多い）
        guard (zeroAtEven == 0) != (zeroAtOdd == 0),
              (zeroAtEven + zeroAtOdd) * 4 >= probe.count / 2 else { return nil }
        let littleEndian = zeroAtOdd > 0
        guard let units = utf16Units(bytes[...], littleEndian: littleEndian) else { return nil }
        let allowedControls: Set<UInt16> = [0x09, 0x0A, 0x0C, 0x0D]
        for unit in units.prefix(binaryProbeLength / 2) where unit < 0x20 && !allowedControls.contains(unit) {
            return nil
        }
        guard let text = String(validating: units, as: UTF16.self) else { return nil }
        return (text, littleEndian ? .utf16LittleEndian : .utf16BigEndian)
    }
}

/// `TextFileDecoder.decode(_:)` の結果。
public enum DecodedFile: Sendable {
    /// テキストとして読めた
    case text(DecodedText)
    /// バイナリ（テキストとして開かない。仕様 ED-06）
    case binary
    /// バイナリには見えないが、対応するどのエンコーディングでも復号できない
    case undecodable
}

/// テキストとして読めたファイル。
public struct DecodedText: Sendable {
    /// 復号した内容。BOM を含まず、改行コードはディスク上のまま
    public let text: String
    /// 判定したエンコーディングと BOM の有無
    public let format: TextFormat
    /// `format` で書き戻すと元のバイト列にそのまま戻るか。
    /// false になりうるのは Shift_JIS と EUC-JP で、変換表で 1 つの文字に複数のバイト列が対応する文字
    /// （CP932 の NEC 選定 IBM 拡張文字と IBM 拡張文字の重複など）を含むとき。
    /// false の文書は、保存で触れていない行の元のバイト列をそのまま書く（`TextDocument`）
    public let roundTripsExactly: Bool
    /// 行頭オフセットの表
    public let lineIndex: LineIndex
    /// インデントの種類。判定できなければ nil
    public let indentation: Indentation?
    /// 元のバイト列。`roundTripsExactly` が false のときだけ持つ
    let originalContents: Data?
}
