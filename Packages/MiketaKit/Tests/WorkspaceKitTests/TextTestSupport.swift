import Foundation
import Testing
import WorkspaceKit

/// テキスト文書のテストに共通の補助。
enum TextTestSupport {
    struct NotText: Error {}
    struct NotEncoded: Error {}

    /// 復号して、テキストでなければテストを失敗させる
    static func decodeText(_ bytes: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) async throws -> DecodedText {
        let result = try await TextFileDecoder.decode(Data(bytes))
        guard case .text(let decoded) = result else {
            Issue.record("テキストとして読めなかった: \(result)", sourceLocation: sourceLocation)
            throw NotText()
        }
        return decoded
    }

    /// 符号化して、表せない文字があればテストを失敗させる
    static func encode(_ text: String, as format: TextFormat, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [UInt8] {
        let result = try await format.encode(text)
        guard case .encoded(let data) = result else {
            Issue.record("符号化できなかった: \(result)", sourceLocation: sourceLocation)
            throw NotEncoded()
        }
        return Array(data)
    }

    static func utf16LE(_ text: String) -> [UInt8] {
        text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    static func utf16BE(_ text: String) -> [UInt8] {
        text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    /// バイト列を改行（CR、LF、CRLF。改行を含める）で行に分ける。UTF-16 は 2 バイトの単位で見る。
    /// Shift_JIS と EUC-JP の 2 バイト文字の 2 バイト目は 0x40 以上なので、CR と LF のバイトは必ず改行である。
    static func byteLines(_ bytes: [UInt8], encoding: TextEncoding) -> [[UInt8]] {
        let width = (encoding == .utf16LittleEndian || encoding == .utf16BigEndian) ? 2 : 1
        func unit(at offset: Int) -> UInt16 {
            switch encoding {
            case .utf16LittleEndian: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
            case .utf16BigEndian: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            default: UInt16(bytes[offset])
            }
        }
        var lines: [[UInt8]] = []
        var start = 0
        var offset = 0
        while offset < bytes.count {
            let value = unit(at: offset)
            offset += width
            if value == 0x0D, offset < bytes.count, unit(at: offset) == 0x0A {
                offset += width
            }
            if value == 0x0D || value == 0x0A {
                lines.append(Array(bytes[start..<offset]))
                start = offset
            }
        }
        lines.append(Array(bytes[start..<bytes.count]))
        return lines
    }

    /// UTF-16 範囲を置き換えた文字列
    static func replacing(_ range: Range<Int>, in text: String, with inserted: String) -> String {
        var units = Array(text.utf16)
        units.replaceSubrange(range, with: inserted.utf16)
        return String(decoding: units, as: UTF16.self)
    }
}
