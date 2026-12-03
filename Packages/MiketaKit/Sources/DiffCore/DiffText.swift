/// 差分で比べる内容（設計書 8.2）。
///
/// 元のバイト列と、行ごとのバイトの範囲（改行を含む）を持つ。行はバイト列の側で分けるので、
/// ステージと破棄で元のバイト列（エンコーディング、改行コード、末尾の改行の有無）をそのまま組み立て直せる。
/// 改行は LF、CRLF、CR の 3 つで、エディタ（`LineIndex`）と行の数え方をそろえる。
/// 末尾が改行で終わるときは、空の最後の行を作らない（`a\n` も `a` も 1 行で、2 つは違う行）。
public struct DiffText: Sendable, Hashable {
    /// 改行を探す単位。呼び出し側がエンコーディングから選ぶ
    public enum LineBreakUnit: Sendable, Hashable {
        /// 1 バイト。UTF-8、Shift_JIS、EUC-JP（どれも 2 バイト目以降に 0x0A と 0x0D が現れない）
        case byte
        /// UTF-16 のリトルエンディアン。2 バイトの単位で改行を探す
        case utf16LittleEndian
        /// UTF-16 のビッグエンディアン。2 バイトの単位で改行を探す
        case utf16BigEndian
    }

    /// 元のバイト列。BOM は 1 行目に含まれる
    public let bytes: [UInt8]
    /// 改行を探した単位
    public let unit: LineBreakUnit
    /// 各行の終わりのオフセット（改行を含む）。行 i は `lineEnds[i - 1]..<lineEnds[i]`
    let lineEnds: [Int]

    public init(bytes: [UInt8], unit: LineBreakUnit = .byte) {
        self.bytes = bytes
        self.unit = unit
        lineEnds = switch unit {
        case .byte: Self.lineEndsOfBytes(bytes)
        case .utf16LittleEndian: Self.lineEndsOfUTF16(bytes, littleEndian: true)
        case .utf16BigEndian: Self.lineEndsOfUTF16(bytes, littleEndian: false)
        }
    }

    /// 文字列を UTF-8 のバイト列にして分ける。未保存のバッファとの比較などに使う
    public init(_ string: String) {
        self.init(bytes: Array(string.utf8))
    }

    /// 行の数
    public var lineCount: Int { lineEnds.count }

    /// 行のバイトの範囲（改行を含む）
    public func byteRange(ofLine line: Int) -> Range<Int> {
        (line == 0 ? 0 : lineEnds[line - 1])..<lineEnds[line]
    }

    /// 行のバイト列（改行を含む）
    public func bytes(ofLine line: Int) -> ArraySlice<UInt8> {
        bytes[byteRange(ofLine: line)]
    }

    /// 最後の行が改行で終わるか。空のテキストは真（印を付ける行がない）
    public var endsWithLineBreak: Bool {
        guard let end = lineEnds.last else { return true }
        switch unit {
        case .byte:
            return bytes[end - 1] == Self.lineFeed || bytes[end - 1] == Self.carriageReturn
        case .utf16LittleEndian, .utf16BigEndian:
            // 奇数個のバイトで終わるなら、最後の行は改行で終わらない
            guard end.isMultiple(of: 2), end >= 2 else { return false }
            let value = unit == .utf16LittleEndian
                ? UInt16(bytes[end - 2]) | UInt16(bytes[end - 1]) << 8
                : UInt16(bytes[end - 2]) << 8 | UInt16(bytes[end - 1])
            return value == UInt16(Self.lineFeed) || value == UInt16(Self.carriageReturn)
        }
    }

    private static let lineFeed: UInt8 = 0x0A
    private static let carriageReturn: UInt8 = 0x0D

    private static func lineEndsOfBytes(_ bytes: [UInt8]) -> [Int] {
        var ends: [Int] = []
        bytes.withUnsafeBufferPointer { buffer in
            let count = buffer.count
            var index = 0
            while index < count {
                let byte = buffer[index]
                if byte == lineFeed {
                    ends.append(index + 1)
                } else if byte == carriageReturn {
                    if index + 1 < count, buffer[index + 1] == lineFeed {
                        index += 1
                    }
                    ends.append(index + 1)
                }
                index += 1
            }
        }
        if ends.last ?? 0 < bytes.count {
            ends.append(bytes.count)
        }
        return ends
    }

    private static func lineEndsOfUTF16(_ bytes: [UInt8], littleEndian: Bool) -> [Int] {
        var ends: [Int] = []
        bytes.withUnsafeBufferPointer { buffer in
            func unit(at index: Int) -> UInt16 {
                let first = UInt16(buffer[index]), second = UInt16(buffer[index + 1])
                return littleEndian ? first | second << 8 : first << 8 | second
            }
            // 奇数個のバイトの最後の 1 バイトは、最後の行に含める
            let limit = buffer.count & ~1
            var index = 0
            while index < limit {
                let value = unit(at: index)
                if value == UInt16(lineFeed) {
                    ends.append(index + 2)
                } else if value == UInt16(carriageReturn) {
                    if index + 2 < limit, unit(at: index + 2) == UInt16(lineFeed) {
                        index += 2
                    }
                    ends.append(index + 2)
                }
                index += 2
            }
        }
        if ends.last ?? 0 < bytes.count {
            ends.append(bytes.count)
        }
        return ends
    }
}
