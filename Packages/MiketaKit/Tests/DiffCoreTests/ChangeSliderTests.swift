import DiffCore
import Testing

/// 後処理（片側だけの変更のずらし）のテスト（設計書 8.2、T27）
struct ChangeSliderTests {
    static let algorithms = DiffAlgorithm.allCases

    private func diff(
        _ old: DiffText, _ new: DiffText, algorithm: DiffAlgorithm, slides: Bool = true
    ) async throws -> LineDiff {
        let result = try await LineDiffer.diff(
            from: old, to: new, options: LineDiffOptions(algorithm: algorithm, slidesChanges: slides))
        #expect(applying(result, to: old, producing: new) == new.bytes)
        return result
    }

    private func diff(
        _ old: [String], _ new: [String], algorithm: DiffAlgorithm, slides: Bool = true
    ) async throws -> LineDiff {
        try await diff(DiffText(lines: old), DiffText(lines: new), algorithm: algorithm, slides: slides)
    }

    // MARK: - 典型の例

    static let functionsBefore = ["func a() {\n", "    x\n", "}\n", "\n", "func c() {\n", "    z\n", "}\n"]
    static let functionsAfter = [
        "func a() {\n", "    x\n", "}\n", "\n", "func b() {\n", "    y\n", "}\n", "\n", "func c() {\n", "    z\n", "}\n",
    ]

    @Test(arguments: algorithms)
    func addedFunctionStartsAtItsSignature(algorithm: DiffAlgorithm) async throws {
        // 「}」、空行、「func b() {」、本体 のようには切らず、閉じ括弧を追加の中に収める
        let result = try await diff(Self.functionsBefore, Self.functionsAfter, algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 4..<4, new: 4..<8)])
    }

    @Test(arguments: algorithms)
    func removedFunctionEndsAtItsClosingBrace(algorithm: DiffAlgorithm) async throws {
        let result = try await diff(Self.functionsAfter, Self.functionsBefore, algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 4..<8, new: 4..<4)])
    }

    @Test(arguments: algorithms)
    func lineAddedBetweenBlankLinesKeepsTrailingBlank(algorithm: DiffAlgorithm) async throws {
        let result = try await diff(["a\n", "\n", "c\n"], ["a\n", "\n", "b\n", "\n", "c\n"], algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 2..<2, new: 2..<4)])
    }

    @Test(arguments: algorithms)
    func addedCommentBlockStaysWithItsFunction(algorithm: DiffAlgorithm) async throws {
        let old = ["func a() {}\n", "\n", "// c\n", "func c() {}\n"]
        let new = ["func a() {}\n", "\n", "// b\n", "// b2\n", "func b() {}\n", "\n", "// c\n", "func c() {}\n"]
        let result = try await diff(old, new, algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 2..<2, new: 2..<6)])
    }

    @Test(arguments: algorithms)
    func deletionSlidesToAlignWithChangeOnOtherSide(algorithm: DiffAlgorithm) async throws {
        // 消した「b」を、q → r の変更に接する位置にずらして 1 つの変更にする
        let result = try await diff(["p\n", "b\n", "b\n", "q\n"], ["p\n", "b\n", "r\n"], algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 2..<4, new: 2..<3)])
    }

    @Test(arguments: algorithms)
    func readsIndentationOfUTF16Text(algorithm: DiffAlgorithm) async throws {
        func utf16(_ lines: [String]) -> DiffText {
            DiffText(bytes: lines.joined().utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }, unit: .utf16LittleEndian)
        }
        // タブのインデント
        let before = Self.functionsBefore.map { $0.replacingOccurrences(of: "    ", with: "\t") }
        let after = Self.functionsAfter.map { $0.replacingOccurrences(of: "    ", with: "\t") }
        let result = try await diff(utf16(before), utf16(after), algorithm: algorithm)
        #expect(result.changes == [LineChange(old: 4..<4, new: 4..<8)])
    }

    @Test(arguments: algorithms)
    func slidingMovesTheEngineResult(algorithm: DiffAlgorithm) async throws {
        // 先頭の行も変えると、共通の末尾の除去が「}」から始まる位置に追加を置く。後処理がそれを直す
        let old = ["// v1\n"] + Self.functionsBefore, new = ["// v2\n"] + Self.functionsAfter
        let raw = try await diff(old, new, algorithm: algorithm, slides: false)
        #expect(raw.changes == [LineChange(old: 0..<1, new: 0..<1), LineChange(old: 3..<3, new: 3..<7)])
        let slid = try await diff(old, new, algorithm: algorithm)
        #expect(slid.changes == [LineChange(old: 0..<1, new: 0..<1), LineChange(old: 5..<5, new: 5..<9)])
    }

    // MARK: - 性質

    @Test(arguments: algorithms)
    func slidingKeepsChangedLineCount(algorithm: DiffAlgorithm) async throws {
        var random = SeededRandomNumberGenerator(seed: 27)
        let vocabulary = ["}\n", "\n", "{\n", "    x\n", "\tx\n", "a\n", "// c\n", "  \n"]
        for _ in 0..<500 {
            let old = (0..<Int.random(in: 0...40, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }
            var new = old
            for _ in 0..<Int.random(in: 0...8, using: &random) {
                let position = Int.random(in: 0...new.count, using: &random)
                let block = (0..<Int.random(in: 1...4, using: &random)).map { _ in
                    vocabulary.randomElement(using: &random)!
                }
                if Bool.random(using: &random) || new.isEmpty {
                    new.insert(contentsOf: block, at: position)
                } else {
                    new.removeSubrange(position..<min(new.count, position + block.count))
                }
            }
            let slid = try await diff(old, new, algorithm: algorithm)
            let raw = try await diff(old, new, algorithm: algorithm, slides: false)
            #expect(slid.changedLineCount == raw.changedLineCount)
            #expect(slid.changes.count <= raw.changes.count)
        }
    }
}
