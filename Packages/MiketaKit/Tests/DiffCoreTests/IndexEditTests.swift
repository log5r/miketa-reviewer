import DiffCore
import Testing

/// 選択からの新しい内容のテスト（設計書 5.3、8.2、10.1、仕様 DF-15、10.4、T30）
struct IndexEditTests {
    private func fileDiff(_ old: DiffText, _ new: DiffText) async throws -> FileDiff {
        FileDiff(old: old, new: new, lines: try await LineDiffer.diff(from: old, to: new))
    }

    private func fileDiff(_ old: String, _ new: String) async throws -> FileDiff {
        try await fileDiff(DiffText(old), DiffText(new))
    }

    private func string(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - 典型の例

    @Test func stagesSelectedHunkOnly() async throws {
        let diff = try await fileDiff("a\nb\nc\nd\ne\nf\ng\nh\n", "A\nb\nc\nd\ne\nf\ng\nH\n")
        #expect(diff.lines.changes.count == 2)
        let first = IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.prefix(1)))
        #expect(string(first.bytes) == "A\nb\nc\nd\ne\nf\ng\nh\n")
        #expect(first.origin == .workingTree)
        let second = IndexEdit.unstage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.suffix(1)))
        #expect(string(second.bytes) == "A\nb\nc\nd\ne\nf\ng\nh\n")
        #expect(second.origin == .repository)
        #expect(string(IndexEdit.discard(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.prefix(1))))
            == "a\nb\nc\nd\ne\nf\ng\nH\n")
    }

    @Test func linesInsideChange() async throws {
        // a、b を x、y に置き換えた変更
        let diff = try await fileDiff("p\na\nb\nq\n", "p\nx\ny\nq\n")
        #expect(diff.lines.changes == [LineChange(old: 1..<3, new: 1..<3)])
        func stage(old: Set<Int>, new: Set<Int>) -> String {
            string(IndexEdit.stage(diff, selection: IndexEdit.Selection(old: old, new: new)).bytes)
        }
        // 並列表示の 1 行を選ぶと、その行の左右が入れ替わる
        #expect(stage(old: [1], new: [1]) == "p\nx\nb\nq\n")
        #expect(stage(old: [2], new: [2]) == "p\na\ny\nq\n")
        // 削除の行だけ、追加の行だけ
        #expect(stage(old: [1], new: []) == "p\nb\nq\n")
        #expect(stage(old: [], new: [2]) == "p\na\nb\ny\nq\n")
        // 変更でない行を選んでも何も変わらない
        #expect(stage(old: [0, 3], new: [0, 3]) == "p\na\nb\nq\n")
    }

    @Test func discardRestoresSelectedLines() async throws {
        let diff = try await fileDiff("p\na\nb\nq\n", "p\nx\ny\nq\n")
        func discard(old: Set<Int>, new: Set<Int>) -> String {
            string(IndexEdit.discard(diff, selection: IndexEdit.Selection(old: old, new: new)))
        }
        #expect(discard(old: [1], new: [1]) == "p\na\ny\nq\n")
        // 追加した x だけを取り消す
        #expect(discard(old: [], new: [1]) == "p\ny\nq\n")
        // 消した a だけを戻す
        #expect(discard(old: [1], new: []) == "p\na\nx\ny\nq\n")
    }

    @Test func gitGUIOrderKeepsLinesFirst() async throws {
        // git gui と同じ並び: 残す行をすべて置いた後に、当てる行を置く
        let diff = try await fileDiff("p\na\nb\nq\n", "p\nx\ny\nq\n")
        func stage(old: Set<Int>, new: Set<Int>) -> String {
            string(IndexEdit.stage(diff, selection: IndexEdit.Selection(old: old, new: new), order: .keptLinesFirst).bytes)
        }
        #expect(stage(old: [1], new: [1]) == "p\nb\nx\nq\n")
        #expect(stage(old: [2], new: [2]) == "p\na\ny\nq\n")
        #expect(stage(old: [], new: [1]) == "p\na\nb\nx\nq\n")
        #expect(stage(old: [1], new: []) == "p\nb\nq\n")
    }

    @Test func gitGUIOrderRevertsWithReversedDiff() async throws {
        // 破棄とアンステージは、残す新側の行をすべて置いた後に、戻す旧側の行を置く
        let diff = try await fileDiff("p\na\nb\nq\n", "p\nx\ny\nq\n")
        func discard(old: Set<Int>, new: Set<Int>) -> String {
            string(IndexEdit.discard(diff, selection: IndexEdit.Selection(old: old, new: new), order: .keptLinesFirst))
        }
        #expect(discard(old: [1], new: [1]) == "p\ny\na\nq\n")
        #expect(discard(old: [1], new: []) == "p\nx\ny\na\nq\n")
        #expect(discard(old: [], new: [1]) == "p\ny\nq\n")
        let unstaged = IndexEdit.unstage(diff, selection: IndexEdit.Selection(old: [1], new: [1]), order: .keptLinesFirst)
        #expect(string(unstaged.bytes) == "p\ny\na\nq\n")
        #expect(unstaged.origin == .repository)
    }

    @Test func ordersDifferOnlyInsideChanges() async throws {
        // 変更をまるごと選ぶなら、並びによらず同じ結果になる
        let diff = try await fileDiff("a\nb\nc\nd\ne\nf\ng\nh\n", "A\nb\nc\nd\ne\nf\ng\nH\nI\n")
        let selection = IndexEdit.Selection(changes: diff.lines.changes.suffix(1))
        #expect(IndexEdit.stage(diff, selection: selection, order: .paired)
            == IndexEdit.stage(diff, selection: selection, order: .keptLinesFirst))
        #expect(IndexEdit.discard(diff, selection: selection, order: .paired)
            == IndexEdit.discard(diff, selection: selection, order: .keptLinesFirst))
    }

    @Test func sideBySideAndInlineSelectionsAgree() async throws {
        // 削除 3 行と追加 2 行の変更から、2 行目と 3 行目にあたる行を両方の表示で選ぶ
        let diff = try await fileDiff("p\na\nb\nc\nq\n", "p\nx\ny\nq\n")
        let sideBySide = DiffRowBuilder.rows(for: diff, layout: .sideBySide, context: 3).rows
        let inline = DiffRowBuilder.rows(for: diff, layout: .inline, context: 3).rows
        let pairs = sideBySide.filter {
            if case .pair(let old, _) = $0 { (old ?? 0) >= 2 } else { false }
        }
        #expect(pairs == [.pair(old: 2, new: 2), .pair(old: 3, new: nil)])
        let lines = inline.filter {
            switch $0 {
            case .removed(let old): old >= 2
            case .added(let new): new >= 2
            default: false
            }
        }
        #expect(lines == [.removed(old: 2), .removed(old: 3), .added(new: 2)])
        let fromPairs = IndexEdit.Selection(rows: pairs, in: diff.lines)
        let fromLines = IndexEdit.Selection(rows: lines, in: diff.lines)
        #expect(fromPairs == fromLines)
        #expect(string(IndexEdit.stage(diff, selection: fromPairs).bytes) == "p\na\ny\nq\n")
        #expect(string(IndexEdit.stage(diff, selection: fromLines).bytes) == "p\na\ny\nq\n")
    }

    @Test func hunkHeaderRowSelectsTheWholeHunk() async throws {
        let diff = try await fileDiff("a\nb\nc\n", "a\nB\nc\nd\n")
        let rows = DiffRowBuilder.rows(for: diff, layout: .inline, context: 3)
        let header = try #require(rows.rows.first { if case .hunkHeader = $0 { true } else { false } })
        let selection = IndexEdit.Selection(rows: [header, .fileHeader], in: diff.lines)
        #expect(selection == IndexEdit.Selection(changes: diff.lines.changes))
        #expect(IndexEdit.stage(diff, selection: selection).bytes == diff.new.bytes)
    }

    // MARK: - 仕様 10.4 のパッチ方式が壊れた例と、末尾の改行

    @Test func keepingLineWithoutBreakThenAddingLaterLine() async throws {
        // インデックスは末尾に改行がない b で終わる。作業ツリーは b に改行を足し、c を加えた
        let diff = try await fileDiff("a\nb", "a\nb\nc\n")
        #expect(diff.lines.changes == [LineChange(old: 1..<2, new: 1..<3)])
        // c の追加だけを選ぶ。パッチ方式では「a\nbc\n」に壊れた
        for order in IndexEdit.LineOrder.allCases {
            let staged = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [2]), order: order)
            #expect(string(staged.bytes) == "a\nb\nc\n")
        }
        // b の改行の追加だけを選ぶ
        #expect(string(IndexEdit.stage(diff, selection: IndexEdit.Selection(old: [1], new: [1])).bytes) == "a\nb\n")
        // c の追加を取り消す
        #expect(string(IndexEdit.discard(diff, selection: IndexEdit.Selection(new: [2]))) == "a\nb\n")
    }

    @Test func addedLineWithoutBreakBeforeKeptLines() async throws {
        // 作業ツリーは改行のない x だけになった。x の追加だけを選ぶと、残る行の前に改行を入れる
        let diff = try await fileDiff("a\r\nb\r\n", "x")
        let staged = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [0]))
        #expect(string(staged.bytes) == "a\r\nx\r\nb\r\n")
    }

    @Test func insertedLineBreakFollowsTheFile() async throws {
        // それまでに出した改行がなければ、新側の改行を使う
        let crlf = try await fileDiff("b", "a\r\nb\r\n")
        #expect(crlf.lines.changes == [LineChange(old: 0..<1, new: 0..<2)])
        #expect(string(IndexEdit.stage(crlf, selection: IndexEdit.Selection(new: [1])).bytes) == "b\r\nb\r\n")
        // どちらにも改行がなければ LF
        let none = try await fileDiff("a", "b")
        #expect(string(IndexEdit.stage(none, selection: IndexEdit.Selection(new: [0])).bytes) == "a\nb")
    }

    // MARK: - 新規ファイルと削除ファイル

    @Test func partOfNewFile() async throws {
        let diff = try await fileDiff("", "x\ny\nz\n")
        #expect(string(IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [1])).bytes) == "y\n")
        #expect(IndexEdit.stage(diff, selection: IndexEdit.Selection()).bytes == [])
        #expect(string(IndexEdit.discard(diff, selection: IndexEdit.Selection(new: [0, 2]))) == "y\n")
    }

    @Test func partOfDeletedFile() async throws {
        let diff = try await fileDiff("x\ny\nz", "")
        #expect(string(IndexEdit.stage(diff, selection: IndexEdit.Selection(old: [1])).bytes) == "x\nz")
        #expect(IndexEdit.stage(diff, selection: IndexEdit.Selection(old: [0, 1, 2])).bytes == [])
        // HEAD から消したものを、1 行だけアンステージする
        #expect(string(IndexEdit.unstage(diff, selection: IndexEdit.Selection(old: [2])).bytes) == "z")
    }

    // MARK: - バイト列の往復

    @Test func keepsCRLFAndMixedLineBreaks() async throws {
        let diff = try await fileDiff("a\r\nb\nc\rd", "a\r\nB\nc\rD\r\n")
        let selection = IndexEdit.Selection(old: [1], new: [1])
        #expect(string(IndexEdit.stage(diff, selection: selection).bytes) == "a\r\nB\nc\rd")
        #expect(string(IndexEdit.discard(diff, selection: selection)) == "a\r\nb\nc\rD\r\n")
    }

    @Test func keepsShiftJISBytes() async throws {
        // 「表」（95 5C）と「ソ」（83 5C）は 2 バイト目が「\」と同じ値
        let old: [UInt8] = [0x95, 0x5C, 0x0D, 0x0A, 0x82, 0xA0, 0x0D, 0x0A, 0x83, 0x5C]
        let new: [UInt8] = [0x95, 0x5C, 0x0D, 0x0A, 0x82, 0xA2, 0x0D, 0x0A, 0x83, 0x5C, 0x0D, 0x0A]
        let diff = try await fileDiff(DiffText(bytes: old), DiffText(bytes: new))
        #expect(IndexEdit.stage(diff, selection: IndexEdit.Selection(old: [1], new: [1])).bytes
            == [0x95, 0x5C, 0x0D, 0x0A, 0x82, 0xA2, 0x0D, 0x0A, 0x83, 0x5C])
        #expect(IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes)).bytes == new)
    }

    @Test(arguments: [DiffText.LineBreakUnit.utf16LittleEndian, .utf16BigEndian])
    func keepsUTF16Bytes(unit: DiffText.LineBreakUnit) async throws {
        func encode(_ string: String) -> [UInt8] {
            let bom: [UInt16] = [0xFEFF]
            return (bom + Array(string.utf16)).flatMap {
                unit == .utf16LittleEndian ? [UInt8($0 & 0xFF), UInt8($0 >> 8)] : [UInt8($0 >> 8), UInt8($0 & 0xFF)]
            }
        }
        let diff = try await fileDiff(DiffText(bytes: encode("a\r\nb\r\nc"), unit: unit),
                                      DiffText(bytes: encode("a\r\nB\r\nc\r\nd"), unit: unit))
        let staged = IndexEdit.stage(diff, selection: IndexEdit.Selection(old: [1], new: [1]))
        #expect(staged.bytes == encode("a\r\nB\r\nc"))
        // 改行のない c を残して d だけを加えると、間に CRLF（UTF-16）が入る
        let tail = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [3]))
        #expect(tail.bytes == encode("a\r\nb\r\nc\r\nd"))
    }

    // MARK: - 性質

    /// 種を固定した、変更のある 2 つの内容
    private func randomPair(using random: inout SeededRandomNumberGenerator) -> (String, String) {
        let vocabulary = ["a\n", "b\n", "c\r\n", "}\n", "\n", "d\r"]
        var old = (0..<Int.random(in: 0...30, using: &random)).map { _ in vocabulary.randomElement(using: &random)! }
        var new = old
        for _ in 0..<Int.random(in: 0...6, using: &random) {
            let position = Int.random(in: 0...new.count, using: &random)
            if Bool.random(using: &random) || new.isEmpty {
                new.insert(vocabulary.randomElement(using: &random)!, at: position)
            } else {
                new.remove(at: min(position, new.count - 1))
            }
        }
        // 最後の行は改行なしにすることがある
        if Bool.random(using: &random), !old.isEmpty { old[old.count - 1] = "end" }
        if Bool.random(using: &random), !new.isEmpty { new[new.count - 1] = "fin" }
        return (old.joined(), new.joined())
    }

    @Test(arguments: IndexEdit.LineOrder.allCases)
    func selectingAllOrNothing(order: IndexEdit.LineOrder) async throws {
        var random = SeededRandomNumberGenerator(seed: 30)
        for _ in 0..<300 {
            let (old, new) = randomPair(using: &random)
            let diff = try await fileDiff(old, new)
            let all = IndexEdit.Selection(changes: diff.lines.changes)
            let none = IndexEdit.Selection()
            #expect(IndexEdit.stage(diff, selection: all, order: order).bytes == diff.new.bytes)
            #expect(IndexEdit.stage(diff, selection: none, order: order).bytes == diff.old.bytes)
            #expect(IndexEdit.unstage(diff, selection: all, order: order).bytes == diff.old.bytes)
            #expect(IndexEdit.unstage(diff, selection: none, order: order).bytes == diff.new.bytes)
            #expect(IndexEdit.discard(diff, selection: all, order: order) == diff.old.bytes)
            #expect(IndexEdit.discard(diff, selection: none, order: order) == diff.new.bytes)
        }
    }

    @Test(arguments: IndexEdit.LineOrder.allCases)
    func stagingInTwoStepsEqualsOneStep(order: IndexEdit.LineOrder) async throws {
        var random = SeededRandomNumberGenerator(seed: 31)
        var checked = 0
        for _ in 0..<300 {
            let (old, new) = randomPair(using: &random)
            let diff = try await fileDiff(old, new)
            guard diff.lines.changes.count >= 2 else { continue }
            // 変更を 2 組に分ける
            var first: [LineChange] = [], second: [LineChange] = []
            for change in diff.lines.changes {
                if Bool.random(using: &random) { first.append(change) } else { second.append(change) }
            }
            let once = IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: first + second), order: order).bytes

            // 1 回目をステージし、新しいインデックスと作業ツリーの差分から、2 回目の変更を探してステージする
            let index = IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: first), order: order).bytes
            let rest = try await fileDiff(DiffText(bytes: index), diff.new)
            let remaining = rest.lines.changes.filter { candidate in
                second.contains { change in
                    change.new == candidate.new
                        && change.old.map { diff.old.bytes(ofLine: $0) } == candidate.old.map { rest.old.bytes(ofLine: $0) }
                }
            }
            // 差分の取り方が変わって 2 回目の変更を見つけられない組は数えない
            guard remaining.count == second.count else { continue }
            let twice = IndexEdit.stage(rest, selection: IndexEdit.Selection(changes: remaining), order: order).bytes
            #expect(twice == once)
            checked += 1
        }
        #expect(checked >= 50)
    }

    @Test func discardIsStageOfTheComplement() async throws {
        // 既定の並びでは、行単位の選択でも、破棄は選ばなかった行をステージした内容と同じになる
        var random = SeededRandomNumberGenerator(seed: 32)
        for _ in 0..<200 {
            let (old, new) = randomPair(using: &random)
            let diff = try await fileDiff(old, new)
            let all = IndexEdit.Selection(changes: diff.lines.changes)
            let selection = IndexEdit.Selection(
                old: all.old.filter { _ in Bool.random(using: &random) },
                new: all.new.filter { _ in Bool.random(using: &random) })
            let complement = IndexEdit.Selection(old: all.old.subtracting(selection.old),
                                                 new: all.new.subtracting(selection.new))
            #expect(IndexEdit.discard(diff, selection: selection)
                == IndexEdit.stage(diff, selection: complement).bytes)
            // 結果の行は、どちらかの側の行のバイト列か、間に入れた改行だけからなる
            let staged = IndexEdit.stage(diff, selection: selection).bytes
            let expectedLength = (0..<diff.old.lineCount).filter { !selection.old.contains($0) || !all.old.contains($0) }
                .reduce(0) { $0 + diff.old.byteRange(ofLine: $1).count }
                + selection.new.reduce(0) { $0 + diff.new.byteRange(ofLine: $1).count }
            #expect(staged.count >= expectedLength && staged.count <= expectedLength + 2)
        }
    }

    @Test func gitGUIOrderRevertIsStageOfReversedDiff() async throws {
        // git gui の並びでは、破棄は、両側を入れ替えた差分に選んだ行を当てた内容と同じになる
        var random = SeededRandomNumberGenerator(seed: 33)
        for _ in 0..<200 {
            let (old, new) = randomPair(using: &random)
            let diff = try await fileDiff(old, new)
            let reversed = try await fileDiff(new, old)
            // 入れ替えた差分が、変更の行の対応まで同じになる組だけを比べる
            guard reversed.lines.changes == diff.lines.changes.map({ LineChange(old: $0.new, new: $0.old) }) else { continue }
            let all = IndexEdit.Selection(changes: diff.lines.changes)
            let selection = IndexEdit.Selection(
                old: all.old.filter { _ in Bool.random(using: &random) },
                new: all.new.filter { _ in Bool.random(using: &random) })
            #expect(IndexEdit.discard(diff, selection: selection, order: .keptLinesFirst)
                == IndexEdit.stage(reversed, selection: IndexEdit.Selection(old: selection.new, new: selection.old),
                                   order: .keptLinesFirst).bytes)
        }
    }
}
