import Foundation
import Testing
import WorkspaceKit

/// 読んで書くと元のバイト列に戻ること、触れていない行のバイト列が変わらないこと（仕様 ED-05、設計書 10.1）。
struct TextRoundTripTests {
    struct Fixture: Sendable, CustomTestStringConvertible {
        let name: String
        let bytes: [UInt8]
        let format: TextFormat
        var testDescription: String { name }
    }

    /// Shift_JIS（CP932）: 日本語、CRLF、波ダッシュ（0x8160）、NEC 特殊文字（①）、バックスラッシュ（0x5C）、
    /// 半角カナ、NEC 選定 IBM 拡張文字（纊 0xED40）、末尾の改行なし
    static let shiftJISBytes: [UInt8] = [
        0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA, 0x0D, 0x0A,   // 日本語 CRLF
        0x81, 0x60, 0x87, 0x40, 0x5C, 0xB1, 0x0D, 0x0A,   // ～①\ｱ CRLF
        0xED, 0x40, 0x82, 0xA0,                           // 纊あ
    ]

    /// EUC-JP: 日本語、LF、波ダッシュ（0xA1C1）、ひらがな、半角カナ（0x8EB1）、末尾の改行あり
    static let eucJPBytes: [UInt8] = [
        0xC6, 0xFC, 0xCB, 0xDC, 0xB8, 0xEC, 0x0A,         // 日本語 LF
        0xA1, 0xC1, 0xA4, 0xA2, 0xA4, 0xA4, 0x8E, 0xB1, 0x0A, // 〜あいｱ LF
    ]

    static let fixtures: [Fixture] = [
        Fixture(name: "UTF-8", bytes: Array("func main() {\n    print(\"こんにちは 😀\")\n}\n".utf8), format: .utf8),
        Fixture(name: "BOM 付き UTF-8", bytes: [0xEF, 0xBB, 0xBF] + Array("a\r\nいろは\r\n".utf8),
                format: TextFormat(encoding: .utf8, hasByteOrderMark: true)),
        Fixture(name: "BOM 付き UTF-16LE", bytes: [0xFF, 0xFE] + TextTestSupport.utf16LE("日本語\r\nabc 😀\n"),
                format: TextFormat(encoding: .utf16LittleEndian, hasByteOrderMark: true)),
        Fixture(name: "BOM 付き UTF-16BE", bytes: [0xFE, 0xFF] + TextTestSupport.utf16BE("日本語\rabc"),
                format: TextFormat(encoding: .utf16BigEndian, hasByteOrderMark: true)),
        Fixture(name: "BOM なし UTF-16LE", bytes: TextTestSupport.utf16LE("let a = 1\nlet b = \"あ\"\n"),
                format: TextFormat(encoding: .utf16LittleEndian)),
        Fixture(name: "BOM なし UTF-16BE", bytes: TextTestSupport.utf16BE("let a = 1\r\nlet b = 2\r\n"),
                format: TextFormat(encoding: .utf16BigEndian)),
        Fixture(name: "Shift_JIS", bytes: shiftJISBytes, format: TextFormat(encoding: .shiftJIS)),
        Fixture(name: "EUC-JP", bytes: eucJPBytes, format: TextFormat(encoding: .eucJP)),
        Fixture(name: "CRLF", bytes: Array("a\r\nb\r\n".utf8), format: .utf8),
        Fixture(name: "CR", bytes: Array("a\rb\rc".utf8), format: .utf8),
        Fixture(name: "末尾の改行なし", bytes: Array("first\nlast".utf8), format: .utf8),
        Fixture(name: "改行コードの混在", bytes: Array("a\nb\r\nc\rd\r\n\n\r".utf8), format: .utf8),
        Fixture(name: "空", bytes: [], format: .utf8),
    ]

    @Test(arguments: fixtures)
    func decodingThenEncodingRestoresBytes(fixture: Fixture) async throws {
        let decoded = try await TextTestSupport.decodeText(fixture.bytes)
        #expect(decoded.format == fixture.format)
        #expect(decoded.roundTripsExactly)
        #expect(decoded.lineIndex == LineIndex(decoded.text))
        let encoded = try await TextTestSupport.encode(decoded.text, as: decoded.format)
        #expect(encoded == fixture.bytes)
    }

    @Test(arguments: fixtures.filter { !$0.bytes.isEmpty })
    func editingOneLineKeepsOtherLinesBytes(fixture: Fixture) async throws {
        let decoded = try await TextTestSupport.decodeText(fixture.bytes)
        let original = TextTestSupport.byteLines(fixture.bytes, encoding: decoded.format.encoding)
        #expect(original.count == decoded.lineIndex.lineCount)

        for line in 0..<decoded.lineIndex.lineCount {
            // 行の内容だけを置き換える（改行は触らない）
            let edited = TextTestSupport.replacing(decoded.lineIndex.range(ofLine: line), in: decoded.text, with: "編集した行")
            let encoded = try await TextTestSupport.encode(edited, as: decoded.format)
            let lines = TextTestSupport.byteLines(encoded, encoding: decoded.format.encoding)
            #expect(lines.count == original.count)
            for other in 0..<original.count where other != line {
                #expect(lines[other] == original[other], "\(line) 行目を編集したとき \(other) 行目")
            }
        }
    }

    @Test func shiftJISDecodesWaveDashAsFullwidthTilde() async throws {
        // CP932 では 0x8160 は U+FF5E（全角チルダ）。macOS で入力される U+301C（波ダッシュ）も 0x8160 に符号化される
        let decoded = try await TextTestSupport.decodeText([0x82, 0xA0, 0x81, 0x60])
        #expect(decoded.format.encoding == .shiftJIS)
        #expect(decoded.text == "あ\u{FF5E}")
        #expect(try await TextTestSupport.encode("あ\u{301C}", as: decoded.format) == [0x82, 0xA0, 0x81, 0x60])
    }

    @Test func eucJPDecodesWaveDashAsWaveDash() async throws {
        let decoded = try await TextTestSupport.decodeText([0xA4, 0xA2, 0xA1, 0xC1])
        #expect(decoded.format.encoding == .eucJP)
        #expect(decoded.text == "あ\u{301C}")
    }

    /// CP932 で 1 つの文字に複数のバイト列が対応する文字は、OS の変換表では元のバイト列に戻らない。
    /// 判定は Shift_JIS のままで、`roundTripsExactly` が false になる（扱いは未決。設計書 11 章）。
    @Test(arguments: [
        ([0x87, 0x9A], "\u{2235}", [0x81, 0xE6]),   // ∵（NEC 特殊文字。JIS の 0x81E6 と重複）
        ([0xFA, 0x5B], "\u{2235}", [0x81, 0xE6]),   // ∵（IBM 拡張文字）
        ([0xEE, 0xF9], "\u{FFE2}", [0x81, 0xCA]),   // ￢（NEC 選定 IBM 拡張文字）
        ([0xFB, 0xFC], "\u{9AD9}", [0xEE, 0xE0]),   // 髙（IBM 拡張文字。Windows が書くバイト列）
    ] as [([UInt8], String, [UInt8])])
    func shiftJISDuplicatesDoNotRoundTrip(bytes: [UInt8], text: String, reencoded: [UInt8]) async throws {
        let input = [0x82, 0xA0] + bytes   // あ + 重複のある文字
        let decoded = try await TextTestSupport.decodeText(input)
        #expect(decoded.format.encoding == .shiftJIS)
        #expect(decoded.text == "あ" + text)
        #expect(!decoded.roundTripsExactly)
        #expect(try await TextTestSupport.encode(decoded.text, as: decoded.format) == [0x82, 0xA0] + reencoded)
    }

    // MARK: - 表せない文字

    @Test func detectsUnrepresentableCharactersInShiftJIS() async throws {
        // 😀 は UTF-16 で 2 単位、¥（U+00A5）は CP932 にない（0x5C はバックスラッシュ）
        let result = try await TextFormat(encoding: .shiftJIS).encode("a😀b¥c\r\nあ")
        #expect(result == .unrepresentable([1..<3, 4..<5]))
    }

    @Test func mergesAdjacentUnrepresentableCharacters() async throws {
        let result = try await TextFormat(encoding: .shiftJIS).encode("x😀😀¥y")
        #expect(result == .unrepresentable([1..<6]))
    }

    @Test func detectsUnrepresentableCharactersInEUCJP() async throws {
        // ① は OS の EUC-JP の変換表で符号化できない
        let result = try await TextFormat(encoding: .eucJP).encode("あ①")
        #expect(result == .unrepresentable([1..<2]))
    }

    @Test(arguments: [
        TextFormat.utf8,
        TextFormat(encoding: .utf16LittleEndian, hasByteOrderMark: true),
        TextFormat(encoding: .utf16BigEndian, hasByteOrderMark: true),
    ])
    func unicodeFormatsRepresentEverything(format: TextFormat) async throws {
        let text = "😀¥①\u{301C}"
        let bytes = try await TextTestSupport.encode(text, as: format)
        let decoded = try await TextTestSupport.decodeText(bytes)
        #expect(decoded.format == format)
        #expect(decoded.text == text)
    }

    @Test func formatWithoutByteOrderMarkSupportIgnoresTheFlag() {
        #expect(TextFormat(encoding: .shiftJIS, hasByteOrderMark: true).hasByteOrderMark == false)
    }

    @Test func encodingIsCancellable() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextFormat.utf8.encode("abc")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
