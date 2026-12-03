import DiffCore
import Testing

struct DiffTextTests {
    private func lines(_ text: DiffText) -> [[UInt8]] {
        (0..<text.lineCount).map { Array(text.bytes(ofLine: $0)) }
    }

    @Test func emptyTextHasNoLines() {
        #expect(DiffText("").lineCount == 0)
        #expect(DiffText(bytes: [], unit: .utf16LittleEndian).lineCount == 0)
    }

    @Test func trailingLineBreakDoesNotAddEmptyLine() {
        #expect(lines(DiffText("a\n")) == [Array("a\n".utf8)])
        #expect(lines(DiffText("a")) == [Array("a".utf8)])
        #expect(lines(DiffText("a\nb")) == [Array("a\n".utf8), Array("b".utf8)])
        #expect(lines(DiffText("\n\n")) == [[0x0A], [0x0A]])
    }

    @Test func treatsLFAndCRLFAndCRAsLineBreaks() {
        let text = DiffText("a\r\nbb\rc\nd")
        #expect(text.lineCount == 4)
        #expect((0..<4).map(text.byteRange(ofLine:)) == [0..<3, 3..<6, 6..<8, 8..<9])
        // CR の直後の LF は同じ改行に含める
        #expect(lines(DiffText("\r\r\n\n")) == [[0x0D], [0x0D, 0x0A], [0x0A]])
        #expect(lines(DiffText("a\r")) == [Array("a\r".utf8)])
    }

    @Test func keepsMultibyteCharactersInByteLines() {
        // Shift_JIS の「表」（0x95 0x5C）。2 バイト目に改行の値は現れない
        let shiftJIS: [UInt8] = [0x95, 0x5C, 0x0D, 0x0A, 0x41]
        #expect(lines(DiffText(bytes: shiftJIS)) == [[0x95, 0x5C, 0x0D, 0x0A], [0x41]])
        #expect(lines(DiffText("日本\n語")) == [Array("日本\n".utf8), Array("語".utf8)])
    }

    @Test func splitsUTF16ByCodeUnits() {
        // U+0A41 は 0x0A を含むが改行ではない。BOM は 1 行目に含まれる
        let littleEndian: [UInt8] = [0xFF, 0xFE, 0x41, 0x0A, 0x0D, 0x00, 0x0A, 0x00, 0x42, 0x00, 0x0A, 0x00, 0x0D, 0x00]
        let text = DiffText(bytes: littleEndian, unit: .utf16LittleEndian)
        #expect((0..<text.lineCount).map(text.byteRange(ofLine:)) == [0..<8, 8..<12, 12..<14])

        let bigEndian: [UInt8] = [0x0A, 0x41, 0x00, 0x0A, 0x00, 0x0D, 0x00, 0x43]
        let big = DiffText(bytes: bigEndian, unit: .utf16BigEndian)
        #expect((0..<big.lineCount).map(big.byteRange(ofLine:)) == [0..<4, 4..<6, 6..<8])
    }

    @Test func oddTrailingByteBelongsToLastLineInUTF16() {
        let text = DiffText(bytes: [0x41, 0x00, 0x0A, 0x00, 0x42], unit: .utf16LittleEndian)
        #expect((0..<text.lineCount).map(text.byteRange(ofLine:)) == [0..<4, 4..<5])
    }
}
