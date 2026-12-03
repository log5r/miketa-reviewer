import Foundation
import Testing
import WorkspaceKit

/// エンコーディングとバイナリの判定（仕様 ED-05、ED-06）。Shift_JIS と EUC-JP の結果は OS の変換表に依存するので、
/// 固定のバイト列で確かめる。
struct TextFileDecoderTests {
    enum Kind: Equatable, CustomStringConvertible {
        case text(TextEncoding)
        case binary
        case undecodable

        var description: String {
            switch self {
            case .text(let encoding): "text(\(encoding))"
            case .binary: "binary"
            case .undecodable: "undecodable"
            }
        }
    }

    static func kind(of bytes: [UInt8]) async throws -> Kind {
        switch try await TextFileDecoder.decode(Data(bytes)) {
        case .text(let decoded): .text(decoded.format.encoding)
        case .binary: .binary
        case .undecodable: .undecodable
        }
    }

    // MARK: - Shift_JIS と EUC-JP

    @Test(arguments: [
        // EUC-JP の「あ」。Shift_JIS では半角カナ 2 文字（､｢）になり、点数で EUC-JP が勝つ
        ([0xA4, 0xA2], Kind.text(.eucJP)),
        // EUC-JP の「亜」。Shift_JIS では半角カナ 2 文字（ｰ｡）
        ([0xB0, 0xA1], .text(.eucJP)),
        // Shift_JIS の「ｱｲ」は EUC-JP の「渦」とも読める。半角カナより漢字が勝つ（短い入力に固有の曖昧さ）
        ([0xB1, 0xB2], .text(.eucJP)),
        // どちらでも漢字 1 文字（Shift_JIS は U+720D、EUC-JP は U+71F9）。同点なので Shift_JIS
        ([0xE0, 0xA1], .text(.shiftJIS)),
        // Shift_JIS の半角カナ 1 文字。EUC-JP としては不正
        ([0xB1], .text(.shiftJIS)),
        // Shift_JIS の「あ」。0x82 は EUC-JP の先頭バイトにならない
        ([0x82, 0xA0], .text(.shiftJIS)),
        // EUC-JP の「日本」。0xFC 0xCB は Shift_JIS の未定義の位置
        ([0xC6, 0xFC, 0xCB, 0xDC], .text(.eucJP)),
    ] as [([UInt8], Kind)])
    func shortAmbiguousJapanese(bytes: [UInt8], expected: Kind) async throws {
        #expect(try await Self.kind(of: bytes) == expected)
    }

    @Test func prefersCandidateThatRoundTrips() async throws {
        // 0xAD 0xA1 は OS の EUC-JP では ⑰ ではなく U+3230 に読めるが書き戻せない。
        // Shift_JIS では半角カナの「ｭ｡」で書き戻せるので、点数によらず Shift_JIS にする
        let decoded = try await TextTestSupport.decodeText([0xAD, 0xA1])
        #expect(decoded.format.encoding == .shiftJIS)
        #expect(decoded.roundTripsExactly)
    }

    @Test func asciiIsUTF8() async throws {
        let decoded = try await TextTestSupport.decodeText(Array("plain ascii\n".utf8))
        #expect(decoded.format == .utf8)
    }

    @Test func invalidUTF8InEveryEncodingIsUndecodable() async throws {
        // Latin-1 の「café」。0xE9 の後に改行が続くので Shift_JIS と EUC-JP でも不正
        #expect(try await Self.kind(of: Array("caf".utf8) + [0xE9, 0x0A]) == .undecodable)
    }

    @Test func byteOrderMarkWithInvalidContentFallsThrough() async throws {
        // UTF-16LE の BOM の後が奇数バイトで、0x00 を含む → バイナリ
        #expect(try await Self.kind(of: [0xFF, 0xFE, 0x61, 0x00, 0x62]) == .binary)
    }

    // MARK: - バイナリ

    static let png: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
    ]
    static let jpegHeader: [UInt8] = [
        0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
        0x00, 0x01, 0x00, 0x00, 0xFF, 0xDB, 0x00, 0x43, 0x00, 0x08, 0x06, 0x06, 0x07, 0x06, 0x05, 0x08,
    ]
    static let gif: [UInt8] = Array("GIF89a".utf8) + [
        0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x21, 0xF9, 0x04,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02,
        0x02, 0x44, 0x01, 0x00, 0x3B,
    ]

    @Test(arguments: [
        ("PNG", png),
        ("JPEG", jpegHeader),
        ("GIF", gif),
        ("NUL を含むテキスト", Array("hello\u{0}world\n".utf8)),
        ("NUL を 1 つ含む長いテキスト（偶数番目）", Array(String(repeating: "abcd", count: 100).utf8) + [0x00, 0x41]),
        ("リトルエンディアンの 16 ビット整数の列", [0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00]),
        ("UTF-32LE（BOM 付き）", [0xFF, 0xFE, 0x00, 0x00, 0x61, 0x00, 0x00, 0x00]),
    ] as [(String, [UInt8])])
    func detectsBinary(name: String, bytes: [UInt8]) async throws {
        #expect(try await Self.kind(of: bytes) == .binary, "\(name)")
    }

    @Test func nullAfterProbeRangeIsText() async throws {
        // git と同じく先頭 8,000 バイトだけを見る
        let bytes = Array(String(repeating: "a", count: 8000).utf8) + [0x00]
        #expect(try await Self.kind(of: bytes) == .text(.utf8))
    }

    @Test(arguments: [
        ("BOM 付き UTF-16LE の日本語だけの文", [0xFF, 0xFE] + TextTestSupport.utf16LE("日本語の文章です。"), TextEncoding.utf16LittleEndian),
        ("BOM 付き UTF-16BE の ASCII", [0xFE, 0xFF] + TextTestSupport.utf16BE("hello\n"), .utf16BigEndian),
        ("BOM なし UTF-16LE のソース", TextTestSupport.utf16LE("int main() {\r\n\treturn 0; // 終了\r\n}\r\n"), .utf16LittleEndian),
        ("BOM なし UTF-16BE のソース", TextTestSupport.utf16BE("x = 1\ny = 2\n"), .utf16BigEndian),
    ] as [(String, [UInt8], TextEncoding)])
    func utf16IsNotBinary(name: String, bytes: [UInt8], encoding: TextEncoding) async throws {
        #expect(try await Self.kind(of: bytes) == .text(encoding), "\(name)")
    }

    @Test func randomBytesAreNotText() async throws {
        var random = SeededRandomNumberGenerator(seed: 7)
        for _ in 0..<50 {
            let bytes = (0..<512).map { _ in UInt8.random(in: 0...255, using: &random) }
            let kind = try await Self.kind(of: bytes)
            #expect(kind == .binary || kind == .undecodable)
        }
    }

    // MARK: - 判定の付随情報

    @Test func decodedTextCarriesLineIndexAndIndentation() async throws {
        let decoded = try await TextTestSupport.decodeText(Array("a {\r\n\tb\r\n}\n".utf8))
        #expect(decoded.lineIndex.lineCount == 4)
        #expect(decoded.lineIndex.lineEndingStatistics == LineEndingStatistics(lf: 1, crlf: 2))
        #expect(decoded.indentation == .tabs)
    }

    @Test func decodingIsCancellable() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextFileDecoder.decode(Data("abc".utf8))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
