import DiffCore
import Testing

struct LineDifferTests {
    static let algorithms = DiffAlgorithm.allCases

    private func diff(_ old: [String], _ new: [String], algorithm: DiffAlgorithm) async throws -> LineDiff {
        let oldText = DiffText(lines: old), newText = DiffText(lines: new)
        let result = try await LineDiffer.diff(
            from: oldText, to: newText, options: LineDiffOptions(algorithm: algorithm))
        #expect(applying(result, to: oldText, producing: newText) == newText.bytes)
        return result
    }

    // MARK: - 典型の入力

    @Test(arguments: algorithms)
    func emptyTexts(algorithm: DiffAlgorithm) async throws {
        #expect(try await diff([], [], algorithm: algorithm) == LineDiff(changes: []))
    }

    @Test(arguments: algorithms)
    func oneSideEmpty(algorithm: DiffAlgorithm) async throws {
        #expect(try await diff([], ["a\n", "b\n"], algorithm: algorithm).changes == [LineChange(old: 0..<0, new: 0..<2)])
        #expect(try await diff(["a\n", "b\n"], [], algorithm: algorithm).changes == [LineChange(old: 0..<2, new: 0..<0)])
    }

    @Test(arguments: algorithms)
    func identicalTexts(algorithm: DiffAlgorithm) async throws {
        let lines = ["a\n", "b\n", "a\n", "c"]
        let result = try await diff(lines, lines, algorithm: algorithm)
        #expect(result == LineDiff(changes: []))
    }

    @Test(arguments: algorithms)
    func trailingLineBreakOnly(algorithm: DiffAlgorithm) async throws {
        let result = try await diff(["a\n", "b"], ["a\n", "b\n"], algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 1..<2, new: 1..<2)])
    }

    @Test(arguments: algorithms)
    func lineEndingsOnly(algorithm: DiffAlgorithm) async throws {
        let result = try await diff(["a\r\n", "b\r\n", "c\r\n"], ["a\r\n", "b\n", "c\r\n"], algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 1..<2, new: 1..<2)])
        let all = try await diff(["a\r\n", "b\r\n"], ["a\n", "b\n"], algorithm: algorithm)
        #expect(all.changes == [LineChange(old: 0..<2, new: 0..<2)])
    }

    @Test(arguments: algorithms)
    func onlyMiddleDiffers(algorithm: DiffAlgorithm) async throws {
        let result = try await diff(
            ["a\n", "b\n", "x\n", "c\n", "d\n"], ["a\n", "b\n", "y\n", "z\n", "c\n", "d\n"], algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 2..<3, new: 2..<4)])
    }

    @Test(arguments: algorithms)
    func allLinesUnique(algorithm: DiffAlgorithm) async throws {
        let old = (0..<50).map { "old \($0)\n" }, new = (0..<40).map { "new \($0)\n" }
        let result = try await diff(old, new, algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 0..<50, new: 0..<40)])
        #expect(result.approximation == nil)
    }

    @Test(arguments: algorithms)
    func unrelatedContent(algorithm: DiffAlgorithm) async throws {
        var random = SeededRandomNumberGenerator(seed: 7)
        let vocabulary = ["}\n", "\n", "{\n", "return x\n", "let a = 1\n", "if y {\n", "// note\n"]
        let old = (0..<300).map { _ in vocabulary.randomElement(using: &random)! }
        let new = (0..<280).map { _ in vocabulary.randomElement(using: &random)! }
        _ = try await diff(old, new, algorithm: algorithm)
    }

    @Test func histogramPrefersRareLines() async throws {
        // 「}」はどこにでもあるので、まれな行（関数の名前）でそろえる
        let old = ["func a() {\n", "}\n", "func b() {\n", "}\n"]
        let new = ["func a() {\n", "}\n", "func c() {\n", "}\n", "func b() {\n", "}\n"]
        let result = try await diff(old, new, algorithm: .histogram)
        #expect(result.changes == [LineChange(old: 2..<2, new: 2..<4)])
    }

    // MARK: - 性質

    /// 小さい語彙の行で、旧側と、それを編集した新側を作る
    private static func randomPair(using random: inout SeededRandomNumberGenerator) -> ([String], [String]) {
        let vocabulary = ["a\n", "b\n", "c\n", "d\n", "\n", "e\r\n", "f"]
        let old = (0..<Int.random(in: 0...40, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }
        var new = old
        for _ in 0..<Int.random(in: 0...12, using: &random) {
            let position = Int.random(in: 0...new.count, using: &random)
            switch Int.random(in: 0..<3, using: &random) {
            case 0: new.insert(vocabulary.randomElement(using: &random)!, at: position)
            case 1 where position < new.count: new.remove(at: position)
            default: if position < new.count { new[position] = vocabulary.randomElement(using: &random)! }
            }
        }
        if Bool.random(using: &random) {
            new = (0..<Int.random(in: 0...40, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }
        }
        return (old, new)
    }

    @Test(arguments: algorithms)
    func applyingDiffToOldProducesNew(algorithm: DiffAlgorithm) async throws {
        var random = SeededRandomNumberGenerator(seed: 2026)
        for _ in 0..<500 {
            let (old, new) = Self.randomPair(using: &random)
            _ = try await diff(old, new, algorithm: algorithm)
        }
    }

    @Test func myersWithoutLimitIsMinimal() async throws {
        var random = SeededRandomNumberGenerator(seed: 31)
        for _ in 0..<500 {
            let (old, new) = Self.randomPair(using: &random)
            let oldText = DiffText(lines: old), newText = DiffText(lines: new)
            let result = try await LineDiffer.diff(
                from: oldText, to: newText, options: LineDiffOptions(algorithm: .myers, myersCostLimit: nil))
            #expect(applying(result, to: oldText, producing: newText) == newText.bytes)
            // 改行のない "f" は次の行とつながるので、DiffText が分けた行で数える
            let oldLines = oldText.lines, newLines = newText.lines
            let common = longestCommonSubsequenceLength(oldLines, newLines)
            #expect(result.changedLineCount == oldLines.count + newLines.count - 2 * common, "\(old) → \(new)")
            #expect(result.approximation == nil)
        }
    }

    @Test(arguments: algorithms)
    func costLimitKeepsDiffValid(algorithm: DiffAlgorithm) async throws {
        var random = SeededRandomNumberGenerator(seed: 5)
        var limited = 0
        for _ in 0..<300 {
            let (old, new) = Self.randomPair(using: &random)
            let oldText = DiffText(lines: old), newText = DiffText(lines: new)
            let result = try await LineDiffer.diff(
                from: oldText, to: newText,
                options: LineDiffOptions(algorithm: algorithm, myersCostLimit: 2))
            #expect(applying(result, to: oldText, producing: newText) == newText.bytes)
            if result.approximation == .costLimited { limited += 1 }
        }
        if algorithm == .myers {
            #expect(limited > 0)
        }
    }

    @Test func costLimitIsReportedOnLargeInput() async throws {
        var random = SeededRandomNumberGenerator(seed: 11)
        let vocabulary = (0..<20).map { "line \($0)\n" }
        let old = (0..<2_000).map { _ in vocabulary.randomElement(using: &random)! }
        let new = (0..<2_000).map { _ in vocabulary.randomElement(using: &random)! }
        let oldText = DiffText(lines: old), newText = DiffText(lines: new)
        let limited = try await LineDiffer.diff(
            from: oldText, to: newText, options: LineDiffOptions(algorithm: .myers, myersCostLimit: 16))
        #expect(limited.approximation == .costLimited)
        #expect(applying(limited, to: oldText, producing: newText) == newText.bytes)
        let minimal = try await LineDiffer.diff(
            from: oldText, to: newText, options: LineDiffOptions(algorithm: .myers, myersCostLimit: nil))
        #expect(minimal.approximation == nil)
        #expect(minimal.changedLineCount <= limited.changedLineCount)
    }

    // MARK: - 打ち切り

    /// 比較の回数が多くなる入力（語彙の小さいランダムな行）
    private static func slowPair() -> (DiffText, DiffText) {
        var random = SeededRandomNumberGenerator(seed: 99)
        let vocabulary = (0..<30).map { "line \($0)\n" }
        let old = (0..<20_000).map { _ in vocabulary.randomElement(using: &random)! }
        let new = (0..<20_000).map { _ in vocabulary.randomElement(using: &random)! }
        return (DiffText(lines: old), DiffText(lines: new))
    }

    @Test(arguments: algorithms)
    func timeoutReturnsWholeFileAsApproximation(algorithm: DiffAlgorithm) async throws {
        let (old, new) = Self.slowPair()
        // 読むたびに 1 秒進む時計。1 回目（0 秒）で期限を 5 秒と決め、6 回目（5 秒）で時間切れになる
        let clock = SteppingClock(step: .seconds(1))
        let result = try await LineDiffer.diff(
            from: old, to: new,
            options: LineDiffOptions(algorithm: algorithm, myersCostLimit: nil, timeLimit: .seconds(5)),
            clock: clock)
        #expect(result == LineDiff(
            changes: [LineChange(old: 0..<old.lineCount, new: 0..<new.lineCount)], approximation: .timedOut))
        #expect(clock.reads == 6)
    }

    /// 1 MB の行 1 つずつの、違う内容。比較の回数はほとんどが行に番号を振るところでかかる
    private static func longLinePair() -> (DiffText, DiffText) {
        (DiffText(bytes: [UInt8](repeating: 0x61, count: 1 << 20)),
         DiffText(bytes: [UInt8](repeating: 0x62, count: 1 << 20)))
    }

    @Test(arguments: algorithms)
    func timeoutWhileInterningLongLines(algorithm: DiffAlgorithm) async throws {
        let (old, new) = Self.longLinePair()
        // 1 回目（0 秒）で期限を 1.5 秒と決め、2 回目（1 秒）は始める前、3 回目（2 秒）は行を読んでいる途中
        let clock = SteppingClock(step: .seconds(1))
        let result = try await LineDiffer.diff(
            from: old, to: new,
            options: LineDiffOptions(algorithm: algorithm, timeLimit: .milliseconds(1500)),
            clock: clock)
        #expect(result == LineDiff(changes: [LineChange(old: 0..<1, new: 0..<1)], approximation: .timedOut))
        #expect(clock.reads == 3)
    }

    @Test(arguments: algorithms)
    func cancellationWhileInterningLongLinesThrows(algorithm: DiffAlgorithm) async throws {
        let (old, new) = Self.longLinePair()
        let clock = SteppingClock(step: .zero) { reads in
            if reads == 3 {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await LineDiffer.diff(
                from: old, to: new,
                options: LineDiffOptions(algorithm: algorithm, timeLimit: .seconds(60)), clock: clock)
        }
        #expect(clock.reads == 3)
    }

    @Test func noTimeoutWithoutTimeLimit() async throws {
        let old = DiffText(lines: ["a\n", "b\n"]), new = DiffText(lines: ["a\n", "c\n"])
        let clock = SteppingClock(step: .seconds(100))
        let result = try await LineDiffer.diff(
            from: old, to: new, options: LineDiffOptions(timeLimit: nil), clock: clock)
        #expect(result.changes == [LineChange(old: 1..<2, new: 1..<2)])
        #expect(clock.reads == 0)
    }

    @Test(arguments: algorithms)
    func cancellationDuringComputationThrows(algorithm: DiffAlgorithm) async throws {
        let (old, new) = Self.slowPair()
        // 時計を 3 回目に読んだとき（計算の途中で確かめたとき）に、計算している Task をキャンセルする
        let clock = SteppingClock(step: .zero) { reads in
            if reads == 3 {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await LineDiffer.diff(
                from: old, to: new,
                options: LineDiffOptions(algorithm: algorithm, myersCostLimit: nil, timeLimit: .seconds(60)),
                clock: clock)
        }
        #expect(clock.reads == 3)
    }

    @Test func cancelledTaskThrowsBeforeComputing() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LineDiffer.diff(from: DiffText("a\n"), to: DiffText("b\n"))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
