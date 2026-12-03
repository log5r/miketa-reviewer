@testable import SyntaxKit
import Testing

struct NewlineIndexTests {
    /// tree-sitter の位置は LF だけで行を数え、列は UTF-16LE のバイト数（UTF-16 単位の 2 倍）。
    @Test func computesTreeSitterPoints() {
        let text = "ab\r\n😀あ\rc\nd"
        let index = NewlineIndex(units: Array(text.utf16))
        #expect(index.offsets == [3, 9])
        // a
        #expect(index.point(at: 0) == .init(row: 0, column: 0))
        // \r（行 0 の 2 文字目）
        #expect(index.point(at: 2) == .init(row: 0, column: 4))
        // 😀 は行 1 の先頭。サロゲートペアなので次の あ は 2 単位後
        #expect(index.point(at: 4) == .init(row: 1, column: 0))
        #expect(index.point(at: 6) == .init(row: 1, column: 4))
        // CR だけでは行が変わらない: c は行 1 の 4 単位目
        #expect(index.point(at: 8) == .init(row: 1, column: 8))
        // d
        #expect(index.point(at: 10) == .init(row: 2, column: 0))
        // 文書の終わり
        #expect(index.point(at: 11) == .init(row: 2, column: 2))
    }

    @Test func replaceMatchesRebuiltIndex() {
        var generator = SeededGenerator(seed: 42)
        let alphabet: [Character] = ["a", "\n", "\r", "😀", "あ"]
        for _ in 0..<1_000 {
            let original = String((0..<Int.random(in: 0...30, using: &generator)).map { _ in
                alphabet.randomElement(using: &generator)!
            })
            let units = Array(original.utf16)
            let start = Int.random(in: 0...units.count, using: &generator)
            let end = Int.random(in: start...units.count, using: &generator)
            let replacement = Array(String((0..<Int.random(in: 0...6, using: &generator)).map { _ in
                alphabet.randomElement(using: &generator)!
            }).utf16)
            var newUnits = units
            newUnits.replaceSubrange(start..<end, with: replacement)

            var index = NewlineIndex(units: units)
            let inserted = NewlineIndex(units: replacement, startingAt: start).offsets
            index.replace(start..<end, replacementLength: replacement.count, inserted: inserted)
            #expect(index == NewlineIndex(units: newUnits))
        }
    }
}
