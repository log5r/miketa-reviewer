import DiffCore
import Testing

/// 行内差分のテスト（設計書 8.2、仕様 DF-02、10.4、T28）
struct InlineDifferTests {
    // MARK: - 分割

    /// トークンの文字列
    private func tokens(_ line: String, _ granularity: InlineGranularity = .word) -> [String] {
        let utf16 = Array(line.utf16)
        return InlineTokenizer.tokenRanges(in: line, granularity: granularity).map {
            String(decoding: utf16[$0], as: UTF16.self)
        }
    }

    @Test func wordsJoinAlphanumericsAndUnderscore() {
        #expect(tokens("let foo_bar1 = _x9") == ["let", " ", "foo_bar1", " ", "=", " ", "_x9"])
    }

    @Test func symbolsAreSingleCharacters() {
        #expect(tokens("a->b(c);") == ["a", "-", ">", "b", "(", "c", ")", ";"])
        #expect(tokens("==") == ["=", "="])
    }

    @Test func whitespaceRunsAreOneToken() {
        #expect(tokens("a \t  b") == ["a", " \t  ", "b"])
        #expect(tokens("\u{3000}全角") == ["\u{3000}", "全", "角"])
    }

    @Test func kanjiAndKanaAreSingleCharacters() {
        #expect(tokens("漢字とカタカナｶﾅー") == ["漢", "字", "と", "カ", "タ", "カ", "ナ", "ｶ", "ﾅ", "ー"])
        #expect(tokens("値value変更") == ["値", "value", "変", "更"])
    }

    @Test func nonASCIILettersJoinWords() {
        // 暫定の規則（設計書 11 章）
        #expect(tokens("naïve straße привет 한국어") == ["naïve", " ", "straße", " ", "привет", " ", "한국어"])
    }

    @Test func emojiAndCombiningCharactersStayWhole() {
        #expect(tokens("a👍🏽b") == ["a", "👍🏽", "b"])
        #expect(tokens("👨‍👩‍👧 x") == ["👨‍👩‍👧", " ", "x"])
        // 結合文字は前の文字と 1 つの文字になる
        #expect(tokens("cafe\u{301} ok") == ["cafe\u{301}", " ", "ok"])
        #expect(tokens("か\u{3099}") == ["か\u{3099}"])
    }

    @Test func characterGranularitySplitsGraphemeClusters() {
        #expect(tokens("ab 👍🏽e\u{301}", .character) == ["a", "b", " ", "👍🏽", "e\u{301}"])
    }

    @Test func tokenRangesAreUTF16() {
        #expect(InlineTokenizer.tokenRanges(in: "a👍🏽b", granularity: .word) == [0..<1, 1..<5, 5..<6])
        #expect(InlineTokenizer.tokenRanges(in: "", granularity: .word) == [])
    }

    // MARK: - 比較

    private func diff(
        _ old: [String], _ new: [String], options: InlineDiffOptions = InlineDiffOptions()
    ) async throws -> InlineDiff {
        let result = try await InlineDiffer.diff(old: old, new: new, options: options)
        #expect(result.old.count == old.count)
        #expect(result.new.count == new.count)
        return result
    }

    @Test func changedWordIsHighlighted() async throws {
        let result = try await diff(["let x = 1"], ["let y = 1"])
        #expect(result.old == [[4..<5]])
        #expect(result.new == [[4..<5]])
    }

    @Test func blockIsComparedAcrossLinesAndSplitPerLine() async throws {
        // 行の境目をまたぐ変更（BETA と GAMMA）が、行ごとの範囲に分かれる
        let result = try await diff(["alpha beta", "gamma delta"], ["alpha BETA", "GAMMA delta"])
        #expect(result.old == [[6..<10], [0..<5]])
        #expect(result.new == [[6..<10], [0..<5]])
    }

    @Test func joinedLinesMatchTokensFromBothLines() async throws {
        // 2 行を 1 行にまとめた変更は、改行の代わりに入った空白だけが変わる
        let result = try await diff(["call(a,", "b)"], ["call(a, b)"])
        #expect(result.old == [[], []])
        #expect(result.new == [[7..<8]])
    }

    @Test func movedLinesInBlockAreComparedAsOneSequence() async throws {
        // 行の数が違っても、対応するトークンは一致する
        let result = try await diff(["a = 1", "b = 2"], ["a = 1", "c = 3", "b = 2"])
        #expect(result.old == [[], []])
        #expect(result.new == [[], nil, []])
    }

    @Test func shortUnchangedGapIsAbsorbed() async throws {
        // 間の「,」（1 文字）は吸収する
        let one = try await diff(["f(a,b)"], ["f(x,y)"])
        #expect(one.old == [[2..<5]])
        #expect(one.new == [[2..<5]])
        // 間の「, 」（2 文字）も吸収する
        let two = try await diff(["f(a, b)"], ["f(x, y)"])
        #expect(two.old == [[2..<6]])
        // 間の「,  」（3 文字）は吸収しない
        let three = try await diff(["f(a,  b)"], ["f(x,  y)"])
        #expect(three.old == [[2..<3, 6..<7]])
        #expect(three.new == [[2..<3, 6..<7]])
    }

    @Test func gapIsNotAbsorbedAtLineEdges() async throws {
        // 変わった箇所が片方にしかない短い一致は、吸収しない
        let result = try await diff(["a.b"], ["x.b"])
        #expect(result.old == [[0..<1]])
    }

    @Test func similarityThresholdBoundary() async throws {
        // 空白以外の 10 文字のうち 4 文字（0.4）が変わっていない: 出す
        let shown = try await diff(["aaaa bbb ccc"], ["aaaa XXX YYY"])
        #expect(shown.old == [[5..<12]])
        #expect(shown.new == [[5..<12]])
        // 10 文字のうち 3 文字（0.3）: 出さない
        let hidden = try await diff(["aaa bbbb ccc"], ["aaa XXXX YYY"])
        #expect(hidden.old == [nil])
        #expect(hidden.new == [nil])
        // 閾値は設定で変えられる
        let lowered = try await diff(
            ["aaa bbbb ccc"], ["aaa XXXX YYY"], options: InlineDiffOptions(similarityThreshold: 0.3))
        #expect(lowered.old == [[4..<12]])
    }

    @Test func similarityIsPerSide() async throws {
        // 旧側は 3 文字のうち 3 文字が残るが、新側は 13 文字のうち 3 文字しか残らない
        let result = try await diff(["abc"], ["abc.defghijkl"])
        #expect(result.old == [[]])
        #expect(result.new == [nil])
    }

    @Test func onlyAddedOrRemovedLinesHaveNoHighlights() async throws {
        let added = try await diff([], ["func f() {}"])
        #expect(added.old == [])
        #expect(added.new == [nil])
        let removed = try await diff(["func f() {}"], [])
        #expect(removed.old == [nil])
    }

    @Test func whitespaceOnlyLines() async throws {
        // 空白だけの行は、変わっていなければ空の範囲、変わっていれば出さない
        let result = try await diff(["x", "  ", "\t"], ["y", "  ", "    "])
        #expect(result.old[1] == [])
        #expect(result.old[2] == nil)
        #expect(result.new[2] == nil)
        // 空行
        let empty = try await diff(["a", ""], ["b", ""])
        #expect(empty.old[1] == [])
    }

    @Test func whitespaceChangeInsideLineIsHighlighted() async throws {
        let result = try await diff(["if (a)  {"], ["if (a) {"])
        #expect(result.old == [[6..<8]])
        #expect(result.new == [[6..<7]])
    }

    @Test func lineOverLengthLimitHasNoHighlights() async throws {
        let options = InlineDiffOptions(maximumLineLength: 10)
        let long = "0123456789 x"
        let atLimit = "abc def gh"
        #expect(atLimit.utf16.count == 10)
        let result = try await diff([long, atLimit], [long + "y", "abc DEF gh"], options: options)
        #expect(result.old == [nil, [4..<7]])
        #expect(result.new == [nil, [4..<7]])
        // 長すぎる行は何とも一致しない（同じ内容の行でも）
        let same = try await diff([long, "p q"], [long, "p r"], options: options)
        #expect(same.old == [nil, [2..<3]])
    }

    @Test func lengthLimitCountsUTF16() async throws {
        let options = InlineDiffOptions(maximumLineLength: 4)
        // 👍🏽 は UTF-16 で 4 単位
        let result = try await diff(["👍🏽", "👍🏽a"], ["👍🏽", "👍🏽b"], options: options)
        #expect(result.old[0] == [])
        #expect(result.old[1] == nil)
    }

    @Test func rangesDoNotSplitSurrogatePairsOrCombiningCharacters() async throws {
        let emoji = try await diff(["x 👍🏽 y"], ["x 👍🏿 y"])
        #expect(emoji.old == [[2..<6]])
        #expect(emoji.new == [[2..<6]])
        let combining = try await diff(
            ["cafe\u{301}"], ["cafe"], options: InlineDiffOptions(granularity: .character))
        #expect(combining.old == [[3..<5]])
        #expect(combining.new == [[3..<4]])
    }

    @Test func characterGranularity() async throws {
        let options = InlineDiffOptions(granularity: .character)
        let result = try await diff(["kitten"], ["sitting"], options: options)
        // k → s、e → i、末尾に g。i と g の間の n（1 文字）は吸収する
        #expect(result.old == [[0..<1, 4..<5]])
        #expect(result.new == [[0..<1, 4..<7]])
        // 単語単位では 1 つの単語が丸ごと変わり、類似度が 0 になる
        let words = try await diff(["kitten"], ["sitting"])
        #expect(words.old == [nil])
    }

    @Test func japaneseTextIsComparedPerCharacter() async throws {
        // 漢字・かなは 1 文字ずつ比べるので、共通の「設定を」が残る（7 文字のうち 3 文字）
        let result = try await diff(["設定を保存する"], ["設定を読み込む"])
        #expect(result.old == [[3..<7]])
        #expect(result.new == [[3..<7]])
        let close = try await diff(["ファイルを保存する"], ["ファイルを上書き保存する"])
        #expect(close.old == [[]])
        #expect(close.new == [[5..<8]])
    }

    @Test func identicalLinesHaveEmptyRanges() async throws {
        let result = try await diff(["same line", "x"], ["same line", "y"])
        #expect(result.old[0] == [])
        #expect(result.new[0] == [])
    }

    // MARK: - 性質

    @Test func rangesAreOrderedDisjointAndInsideLines() async throws {
        var random = SeededRandomNumberGenerator(seed: 28)
        let vocabulary = ["foo", "bar", " ", "  ", "(", ")", ",", "値", "か", "👍🏽", "e\u{301}", "x1", "_"]
        func line() -> String {
            (0..<Int.random(in: 0...12, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }.joined()
        }
        for _ in 0..<300 {
            let old = (0..<Int.random(in: 0...4, using: &random)).map { _ in line() }
            var new = old.map { line in
                Bool.random(using: &random) ? line : line + vocabulary.randomElement(using: &random)!
            }
            if Bool.random(using: &random) { new.append(line()) }
            for granularity in InlineGranularity.allCases {
                let result = try await diff(old, new, options: InlineDiffOptions(granularity: granularity))
                for (lines, ranges) in [(old, result.old), (new, result.new)] {
                    for (line, lineRanges) in zip(lines, ranges) {
                        guard let lineRanges else { continue }
                        let boundaries = Set(InlineTokenizer.tokenRanges(in: line, granularity: .character)
                            .flatMap { [$0.lowerBound, $0.upperBound] })
                        var end = -1
                        for range in lineRanges {
                            #expect(!range.isEmpty)
                            #expect(range.lowerBound > end)
                            #expect(range.upperBound <= line.utf16.count)
                            #expect(boundaries.contains(range.lowerBound) && boundaries.contains(range.upperBound))
                            end = range.upperBound
                        }
                    }
                }
                let same = try await diff(old, old, options: InlineDiffOptions(granularity: granularity))
                #expect(same.old.allSatisfy { $0 == [] })
            }
        }
    }

    // MARK: - キャンセル

    @Test func cancellationThrows() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await InlineDiffer.diff(old: ["a b"], new: ["a c"])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func cancellationDuringLargeBlockThrows() async throws {
        let old = (0..<20_000).map { "let value\($0) = compute(\($0))" }
        let new = (0..<20_000).map { "let value\($0) = compute(\($0 + 1))" }
        let task = Task { try await InlineDiffer.diff(old: old, new: new) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
