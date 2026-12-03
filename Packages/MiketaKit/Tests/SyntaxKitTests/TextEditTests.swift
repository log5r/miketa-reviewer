import Foundation
@testable import SyntaxKit
import Testing

struct TextEditTests {
    @Test func makesEditFromTextStorageNotification() {
        // "abcdef" の "cd"（2..<4）を "XYZ" に置き換えた: editedRange は 2..<5、changeInLength は +1
        let edit = TextEdit(editedRange: 2..<5, changeInLength: 1)
        #expect(edit.range == 2..<4)
        #expect(edit.replacementLength == 3)
        #expect(edit.newRange == 2..<5)
        #expect(edit.changeInLength == 1)

        let deletion = TextEdit(editedRange: 3..<3, changeInLength: -2)
        #expect(deletion.range == 3..<5)
        #expect(deletion.replacementLength == 0)
    }

    /// 2 つの編集をまとめた編集を元の文書に行うと、2 つを順に行った結果と同じになる。
    @Test func composesConsecutiveEdits() {
        var generator = SeededGenerator(seed: 0x5EED)
        for _ in 0..<2_000 {
            let original = randomUnits(length: Int.random(in: 0...20, using: &generator), using: &generator)
            let (first, afterFirst) = randomEdit(of: original, using: &generator)
            let (second, afterSecond) = randomEdit(of: afterFirst, using: &generator)
            let combined = first.followed(by: second)

            #expect(combined.range.upperBound <= original.count)
            #expect(combined.changeInLength == first.changeInLength + second.changeInLength)
            var rebuilt = original
            rebuilt.replaceSubrange(combined.range, with: afterSecond[combined.newRange])
            #expect(rebuilt == afterSecond)
        }
    }

    private func randomUnits(length: Int, using generator: inout SeededGenerator) -> [Character] {
        (0..<length).map { _ in Character(UnicodeScalar(UInt8.random(in: 97...122, using: &generator))) }
    }

    private func randomEdit(
        of text: [Character], using generator: inout SeededGenerator
    ) -> (TextEdit, [Character]) {
        let start = Int.random(in: 0...text.count, using: &generator)
        let end = Int.random(in: start...text.count, using: &generator)
        let replacement = randomUnits(length: Int.random(in: 0...5, using: &generator), using: &generator)
        var result = text
        result.replaceSubrange(start..<end, with: replacement)
        return (TextEdit(range: start..<end, replacementLength: replacement.count), result)
    }
}

/// 種を固定した疑似乱数（SplitMix64）
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
