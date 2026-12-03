import Foundation
import Testing
import WorkspaceKit

struct LineIndexTests {
    // MARK: - 全体の走査

    @Test func emptyTextHasOneEmptyLine() {
        let index = LineIndex("")
        #expect(index.lineCount == 1)
        #expect(index.range(ofLine: 0) == 0..<0)
        #expect(index.lineEnding(ofLine: 0) == nil)
        #expect(index.line(containing: 0) == 0)
        #expect(index == LineIndex())
    }

    @Test func treatsCRAndLFAndCRLFAsSeparators() {
        let index = LineIndex("a\r\nbb\rc\nd")
        #expect(index.lineCount == 4)
        #expect(index.utf16Length == 9)
        #expect((0..<4).map { index.range(ofLine: $0) } == [0..<1, 3..<5, 6..<7, 8..<9])
        #expect((0..<4).map { index.lineEnding(ofLine: $0) } == [.crlf, .cr, .lf, nil])
        #expect((0..<4).map { index.rangeIncludingLineEnding(ofLine: $0) } == [0..<3, 3..<6, 6..<8, 8..<9])
        #expect(index.lineEndingStatistics == LineEndingStatistics(lf: 1, crlf: 1, cr: 1))
    }

    @Test func textEndingWithLineBreakHasTrailingEmptyLine() {
        let index = LineIndex("a\n")
        #expect(index.lineCount == 2)
        #expect(index.range(ofLine: 1) == 2..<2)
        #expect(index.line(containing: 2) == 1)
    }

    @Test func consecutiveBreaksAreSeparateLines() {
        // CR、CRLF、LF の順。CR の直後の CRLF は CR と CRLF に分かれる
        let index = LineIndex("\r\r\n\n")
        #expect(index.lineCount == 4)
        #expect((0..<3).map { index.lineEnding(ofLine: $0) } == [.cr, .crlf, .lf])
        #expect((0..<4).map { index.lineStart($0) } == [0, 1, 3, 4])
    }

    @Test func offsetsAreUTF16Units() {
        let index = LineIndex("😀あ\nb")
        #expect(index.utf16Length == 5)
        #expect(index.range(ofLine: 0) == 0..<3)
        #expect(index.lineStart(1) == 4)
    }

    @Test func lineContainingOffset() {
        let index = LineIndex("ab\r\ncd\n")
        #expect([0, 1, 2, 3, 4, 5, 6, 7].map { index.line(containing: $0) } == [0, 0, 0, 0, 1, 1, 1, 2])
    }

    @Test func bridgedStringGivesSameIndexAsNativeString() {
        // NSString から来た文字列は UTF-8 の連続した記憶域を持たないので、UTF-16 で走査する経路を通る
        let source = "first\r\n二行目\rthird 😀\nlast"
        let bridged = NSString(string: source) as String
        #expect(LineIndex(bridged) == LineIndex(source))
    }

    // MARK: - 差分の更新（個別の場合）

    @Test(arguments: [
        // (元の文字列, 置き換える範囲, 挿入する文字列)
        ("a\rb", 2..<2, "\n"),           // CR の直後に LF を入れて CRLF になる
        ("a\nb", 1..<1, "\r"),           // LF の直前に CR を入れて CRLF になる
        ("a\r\nb", 2..<2, "x"),          // CRLF の間に挿入すると CR と LF に分かれる
        ("a\r\nb", 2..<2, "\r\n"),       // CRLF の間に CRLF を挿入
        ("a\r\nb", 1..<2, ""),           // CRLF の CR を削除すると LF になる
        ("a\r\nb", 2..<3, ""),           // CRLF の LF を削除すると CR になる
        ("a\rx\nb", 2..<3, ""),          // CR と LF の間の文字を削除すると CRLF にまとまる
        ("a\r\nb\r\nc", 1..<6, ""),      // 複数の改行をまたぐ削除
        ("a\r\nb\r\nc", 2..<5, "\n\r"),  // 改行の途中から途中までの置き換え
        ("abc", 0..<0, "\r\n\r"),        // 先頭への挿入
        ("abc\r", 4..<4, "\n"),          // 末尾の CR の後に LF
        ("\r\n", 0..<2, ""),             // 全部の削除
        ("x\ny", 0..<3, "a\rb\r\nc"),    // 全体の置き換え
    ])
    func incrementalUpdateMatchesFullScan(original: String, range: Range<Int>, inserted: String) {
        var index = LineIndex(original)
        index.replace(range, with: inserted)
        #expect(index == LineIndex(Self.replacing(range, in: original, with: inserted)))
    }

    // MARK: - 差分の更新（性質）

    /// 種を固定した乱数の編集列で、差分の更新が全体の走査と常に一致することを確かめる。
    /// 文字は CR と LF が隣り合いやすいように選ぶ（CRLF の間への挿入・削除、CR の直後への LF の挿入を含む）。
    @Test(arguments: [1, 2, 3, 42, 2026] as [UInt64])
    func randomEditsMatchFullScan(seed: UInt64) {
        var random = SeededRandomNumberGenerator(seed: seed)
        let pieces = ["a", "b", "\r", "\n", "\r\n", "あ", " "]
        func randomText(maxPieces: Int) -> String {
            (0..<Int.random(in: 0...maxPieces, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
        }

        var text = Array(randomText(maxPieces: 40).utf16)
        var index = LineIndex(String(decoding: text, as: UTF16.self))
        var insertionsBetweenCRAndLF = 0
        for step in 0..<1500 {
            let lower = Int.random(in: 0...text.count, using: &random)
            let upper = Int.random(in: lower...min(text.count, lower + 6), using: &random)
            let inserted = Array(randomText(maxPieces: step % 50 == 0 ? 30 : 3).utf16)
            if lower > 0, lower < text.count, text[lower - 1] == 0x0D, text[lower] == 0x0A { insertionsBetweenCRAndLF += 1 }

            index.replace(lower..<upper, withUTF16: inserted)
            text.replaceSubrange(lower..<upper, with: inserted)

            let expected = LineIndex(String(decoding: text, as: UTF16.self))
            guard index == expected else {
                Issue.record("種 \(seed) の \(step) 回目の編集で食い違った")
                return
            }
        }
        // 境界の場合を実際に通っていること
        #expect(insertionsBetweenCRAndLF > 0)
    }

    @Test func largeDocumentUpdate() {
        // 10 万行の文書の中ほどで編集して、全体の走査と一致することを確かめる
        let line = "let value = 12345 // コメント\r\n"
        let text = String(repeating: line, count: 100_000)
        var index = LineIndex(text)
        #expect(index.lineCount == 100_001)
        let offset = index.lineStart(50_000)
        index.replace(offset..<(offset + 2), with: "\n\n\r")
        let edited = Self.replacing(offset..<(offset + 2), in: text, with: "\n\n\r")
        #expect(index == LineIndex(edited))
        #expect(index.line(containing: index.lineStart(99_999)) == 99_999)
    }

    // MARK: - 多数派と混在

    @Test(arguments: [
        (LineEndingStatistics(), nil as LineEnding?, false),
        (LineEndingStatistics(lf: 3), .lf, false),
        (LineEndingStatistics(lf: 1, crlf: 2), .crlf, true),
        (LineEndingStatistics(lf: 1, crlf: 1, cr: 3), .cr, true),
        // 同数のときは LF、CRLF、CR の順に優先する
        (LineEndingStatistics(lf: 2, crlf: 2), .lf, true),
        (LineEndingStatistics(crlf: 2, cr: 2), .crlf, true),
        (LineEndingStatistics(lf: 1, crlf: 1, cr: 1), .lf, true),
    ])
    func dominantAndMixed(statistics: LineEndingStatistics, dominant: LineEnding?, mixed: Bool) {
        #expect(statistics.dominant == dominant)
        #expect(statistics.isMixed == mixed)
    }

    @Test func statisticsFollowEdits() {
        var index = LineIndex("a\r\nb\r\nc\n")
        #expect(index.lineEndingStatistics.dominant == .crlf)
        // CRLF を 1 つ LF にすると同数になり、LF が優先される
        index.replace(1..<2, with: "")
        #expect(index.lineEndingStatistics == LineEndingStatistics(lf: 2, crlf: 1))
        #expect(index.lineEndingStatistics.dominant == .lf)
    }

    static func replacing(_ range: Range<Int>, in text: String, with inserted: String) -> String {
        var units = Array(text.utf16)
        units.replaceSubrange(range, with: inserted.utf16)
        return String(decoding: units, as: UTF16.self)
    }
}
