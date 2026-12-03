import Foundation

/// 文書の文字エンコーディング（仕様 ED-05、設計書 8.1）。
///
/// Shift_JIS と EUC-JP の変換は OS（Foundation と CoreFoundation）の変換表を使う。
/// `shiftJIS` は Windows-31J（CP932。NEC 特殊文字と IBM 拡張文字を含む）である。
public enum TextEncoding: Sendable, Hashable, CaseIterable {
    case utf8
    case utf16LittleEndian
    case utf16BigEndian
    /// Windows-31J（CP932）。`String.Encoding.shiftJIS`
    case shiftJIS
    /// EUC-JP。`String.Encoding.japaneseEUC`
    case eucJP

    /// BOM のバイト列。UTF-8 と UTF-16 だけが持つ
    public var byteOrderMark: [UInt8]? {
        switch self {
        case .utf8: [0xEF, 0xBB, 0xBF]
        case .utf16LittleEndian: [0xFF, 0xFE]
        case .utf16BigEndian: [0xFE, 0xFF]
        case .shiftJIS, .eucJP: nil
        }
    }

    /// Foundation の変換を使うエンコーディング
    var foundationEncoding: String.Encoding? {
        switch self {
        case .shiftJIS: .shiftJIS
        case .eucJP: .japaneseEUC
        case .utf8, .utf16LittleEndian, .utf16BigEndian: nil
        }
    }
}

/// 保存に使う形式。エンコーディングと BOM の有無（設計書 8.1）。
public struct TextFormat: Sendable, Hashable {
    public var encoding: TextEncoding
    /// 先頭に BOM を書くか。BOM を持てないエンコーディングでは常に false
    public var hasByteOrderMark: Bool

    public init(encoding: TextEncoding, hasByteOrderMark: Bool = false) {
        self.encoding = encoding
        self.hasByteOrderMark = hasByteOrderMark && encoding.byteOrderMark != nil
    }

    /// BOM なしの UTF-8。新しい文書の既定と、表せない文字があるときの「UTF-8 で保存」に使う
    public static let utf8 = TextFormat(encoding: .utf8)

    /// 文字列をこの形式のバイト列にする。改行コードは変えない（バッファにディスク上のまま保持している）。
    ///
    /// 元のエンコーディングで表せない文字があれば、欠落させずに `.unrepresentable` を返す（仕様 ED-05）。
    /// 投げるのは `CancellationError` だけ。
    @concurrent
    public func encode(_ text: String) async throws -> TextEncodingResult {
        try encodeSynchronously(text, checkingCancellation: true)
    }

    func encodeSynchronously(_ text: String, checkingCancellation: Bool) throws -> TextEncodingResult {
        if checkingCancellation { try Task.checkCancellation() }
        var data = Data(hasByteOrderMark ? encoding.byteOrderMark ?? [] : [])
        switch encoding {
        case .utf8:
            data.append(contentsOf: text.utf8)
        case .utf16LittleEndian, .utf16BigEndian:
            let littleEndian = encoding == .utf16LittleEndian
            data.reserveCapacity(data.count + text.utf16.count * 2)
            for unit in text.utf16 {
                let value = littleEndian ? unit.littleEndian : unit.bigEndian
                withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
            }
        case .shiftJIS, .eucJP:
            let foundationEncoding = encoding.foundationEncoding!
            guard let encoded = text.data(using: foundationEncoding, allowLossyConversion: false) else {
                return .unrepresentable(
                    try Self.unrepresentableRanges(in: text, encoding: foundationEncoding, checkingCancellation: checkingCancellation)
                )
            }
            data.append(encoded)
        }
        if checkingCancellation { try Task.checkCancellation() }
        return .encoded(data)
    }

    /// 表せない文字（書記素クラスタ単位）の UTF-16 範囲。隣り合うものはまとめる。
    /// 文字ごとに変換を試し、同じ文字の結果は使い回す。ASCII はどちらのエンコーディングでも表せる。
    private static func unrepresentableRanges(
        in text: String, encoding: String.Encoding, checkingCancellation: Bool
    ) throws -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var cache: [Character: Bool] = [:]
        var offset = 0
        for (index, character) in text.enumerated() {
            if checkingCancellation, index & 0xFFFF == 0 { try Task.checkCancellation() }
            let length = character.utf16.count
            defer { offset += length }
            if character.isASCII { continue }
            let representable: Bool
            if let cached = cache[character] {
                representable = cached
            } else {
                representable = String(character).data(using: encoding, allowLossyConversion: false) != nil
                cache[character] = representable
            }
            guard !representable else { continue }
            if let lastRange = ranges.last, lastRange.upperBound == offset {
                ranges[ranges.count - 1] = lastRange.lowerBound..<(offset + length)
            } else {
                ranges.append(offset..<(offset + length))
            }
        }
        // 文字ごとには表せるのに全体の変換が失敗した場合も、黙って保存させない
        return ranges.isEmpty ? [0..<text.utf16.count] : ranges
    }
}

/// `TextFormat.encode(_:)` の結果。
public enum TextEncodingResult: Sendable, Hashable {
    /// 書き込むバイト列（BOM を含む）
    case encoded(Data)
    /// 元のエンコーディングで表せない文字がある。値はその UTF-16 範囲（昇順、重ならない）
    case unrepresentable([Range<Int>])
}
