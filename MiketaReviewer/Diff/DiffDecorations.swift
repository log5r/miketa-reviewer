import DiffCore
import Foundation
import SyntaxKit
import WorkspaceKit
import os

/// 差分の行の飾り（T44。設計書 8.2 の「行の飾り」。仕様 DF-02、DF-03、10.4、10.6、NFR-04）。
///
/// シンタックスハイライトは、両側をそれぞれ 1 回パースして木を保ち、見えている行のうちまだ求めていない行だけにクエリを
/// かける。行内差分は、見えている行を含む変更ブロックだけを求め、見えなくなったブロックの計算は止める。
/// どちらも結果を行番号で保ち、届いたら `onChange` で知らせる
@MainActor
final class DiffDecorations {
    enum Side: Sendable {
        case old
        case new
    }

    typealias InlineDiffing = @Sendable ([String], [String], InlineDiffOptions) async throws -> InlineDiff

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "Diff.decorations")

    /// 飾りが届いた行（旧側、新側の行番号）
    var onChange: ((_ old: IndexSet, _ new: IndexSet) -> Void)?

    /// 行内差分の求め方（粒度を受け取る口。設定は T52）。変えると、保った結果を捨てて見えているブロックを求め直す
    var inlineOptions: InlineDiffOptions {
        didSet {
            guard inlineOptions != oldValue else { return }
            for task in inlineTasks.values {
                task.cancel()
            }
            inlineTasks = [:]
            let cleared = inlineResults.keys.map { blocks[$0] }
            inlineResults = [:]
            if !cleared.isEmpty {
                onChange?(Self.lines(of: cleared, \.old), Self.lines(of: cleared, \.new))
            }
            requestInlineDiffs()
        }
    }

    private let content: DiffViewContent
    private let highlighter: any SyntaxHighlighting
    private let inlineDiffer: InlineDiffing
    private let oldSide: SideHighlights
    private let newSide: SideHighlights
    /// 両側に行がある変更ブロック（位置の順）
    let blocks: [LineChange]
    private var inlineResults: [Int: InlineDiff] = [:]
    private var inlineTasks: [Int: Task<Void, Never>] = [:]
    private var visibleOld: Range<Int>?
    private var visibleNew: Range<Int>?
    private var isCancelled = false

    init(
        content: DiffViewContent,
        language: LanguageID?,
        inlineOptions: InlineDiffOptions = .init(),
        highlighter: any SyntaxHighlighting = SyntaxHighlighter(),
        inlineDiffer: @escaping InlineDiffing = { old, new, options in try await InlineDiffer.diff(old: old, new: new, options: options) }
    ) {
        self.content = content
        self.inlineOptions = inlineOptions
        self.highlighter = highlighter
        self.inlineDiffer = inlineDiffer
        blocks = content.diff.lines.changes.filter { !$0.old.isEmpty && !$0.new.isEmpty }
        oldSide = SideHighlights(lines: content.oldLines)
        newSide = SideHighlights(lines: content.newLines)
        for side in [Side.old, .new] {
            startParsing(side, language: language)
        }
    }

    /// 計算をすべて止める（差分ビューが内容を置き換えたとき、閉じたとき）
    func cancel() {
        isCancelled = true
        for state in [oldSide, newSide] {
            state.parseTask?.cancel()
            state.queryTask?.cancel()
            state.parseTask = nil
            state.queryTask = nil
            state.queryLines = nil
        }
        for task in inlineTasks.values {
            task.cancel()
        }
        inlineTasks = [:]
    }

    // MARK: - 引く

    /// 行のハイライト（行の中の UTF-16 の範囲）。まだ求めていなければ空
    func highlights(_ side: Side, line: Int) -> [HighlightRun] {
        state(side).runs[line] ?? []
    }

    /// 行内差分の強調する範囲（行の中の UTF-16 の範囲）。nil は強調を出さない（まだ求めていないときも）
    func inlineChanges(_ side: Side, line: Int) -> [Range<Int>]? {
        let keyPath: KeyPath<LineChange, Range<Int>> = side == .old ? \.old : \.new
        guard let index = Self.blockIndex(containing: line, in: blocks, keyPath), let result = inlineResults[index] else { return nil }
        let offset = line - blocks[index][keyPath: keyPath].lowerBound
        let lines = side == .old ? result.old : result.new
        return lines.indices.contains(offset) ? lines[offset] : nil
    }

    // MARK: - 見えている行

    /// 見えている行の範囲を受け、足りない飾りを求め、要らなくなった行内差分の計算を止める
    func requestVisible(old: Range<Int>?, new: Range<Int>?) {
        guard !isCancelled else { return }
        visibleOld = old
        visibleNew = new
        requestHighlights(.old)
        requestHighlights(.new)
        requestInlineDiffs()
    }

    /// 表の行から、旧側と新側の行番号の範囲を求める。詰め行、見出し、折りたたみの行は数えない
    static func visibleLines(of rows: some Collection<DiffRow>) -> (old: Range<Int>?, new: Range<Int>?) {
        var old: ClosedRange<Int>?
        var new: ClosedRange<Int>?
        func include(_ line: Int?, in range: inout ClosedRange<Int>?) {
            guard let line else { return }
            range = range.map { min($0.lowerBound, line)...max($0.upperBound, line) } ?? line...line
        }
        for row in rows {
            let lines = DiffViewController.lines(of: row)
            include(lines.old, in: &old)
            include(lines.new, in: &new)
        }
        return (old.map { $0.lowerBound..<($0.upperBound + 1) }, new.map { $0.lowerBound..<($0.upperBound + 1) })
    }

    // MARK: - シンタックスハイライト（DF-03）

    /// 片側の状態
    private final class SideHighlights {
        let lines: [String]
        /// 行をつないだ文字列での各行の先頭（UTF-16）
        let lineStarts: [Int]
        let lineLengths: [Int]
        let text: String
        var tree: SyntaxTree?
        var parseTask: Task<Void, Never>?
        var queryTask: Task<Void, Never>?
        /// 実行中のクエリが求めている行
        var queryLines: Range<Int>?
        /// 実行中のクエリの番号。古いクエリの結果を捨てる
        var queryToken: UInt64 = 0
        /// クエリをかけ終えた行
        var highlighted = IndexSet()
        var runs: [Int: [HighlightRun]] = [:]

        init(lines: [String]) {
            self.lines = lines
            var starts: [Int] = []
            var lengths: [Int] = []
            starts.reserveCapacity(lines.count)
            lengths.reserveCapacity(lines.count)
            var offset = 0
            for line in lines {
                let length = line.utf16.count
                starts.append(offset)
                lengths.append(length)
                offset += length + 1
            }
            lineStarts = starts
            lineLengths = lengths
            text = lines.joined(separator: "\n")
        }

        var utf16Length: Int { max((lineStarts.last ?? 0) + (lineLengths.last ?? 0), 0) }
    }

    private func state(_ side: Side) -> SideHighlights {
        side == .old ? oldSide : newSide
    }

    /// その側をハイライトするか。巨大な側（巨大ファイルの「差分を表示」で開いたもの）はパースしない
    nonisolated static func highlightsSide(lineCount: Int, utf16Length: Int) -> Bool {
        lineCount > 0 && lineCount <= DiffTabComputer.maximumLineCount && utf16Length <= DiffTabComputer.maximumByteCount
    }

    private func startParsing(_ side: Side, language: LanguageID?) {
        let state = state(side)
        guard let language, Self.highlightsSide(lineCount: state.lines.count, utf16Length: state.utf16Length) else { return }
        let highlighter = highlighter
        let text = state.text
        state.parseTask = Task { [weak self] in
            let tree: SyntaxTree
            do {
                tree = try await highlighter.parse(text, language: language)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("差分の側をパースできなかった（\(language.rawValue, privacy: .public)）: \(String(describing: error), privacy: .public)")
                return
            }
            guard let self, !self.isCancelled, !Task.isCancelled else { return }
            let state = self.state(side)
            state.parseTask = nil
            state.tree = tree
            self.requestHighlights(side)
        }
    }

    /// 見えている行のうち、まだクエリをかけていない行にクエリをかける。実行中のクエリがその行を含んでいれば待ち、
    /// 含んでいなければ止めてかけ直す（続けてスクロールしても、同じ行を求め直し続けない）
    private func requestHighlights(_ side: Side) {
        let state = state(side)
        guard let tree = state.tree, let visible = side == .old ? visibleOld : visibleNew else { return }
        let lines = visible.clamped(to: 0..<state.lines.count)
        var missing = IndexSet(integersIn: lines)
        missing.subtract(state.highlighted)
        guard let first = missing.first, let last = missing.last else { return }
        let queried = first..<(last + 1)
        if state.queryTask != nil, let inFlight = state.queryLines, inFlight.contains(first), inFlight.contains(last) {
            return
        }
        let range = state.lineStarts[first]..<(state.lineStarts[last] + state.lineLengths[last])
        state.queryTask?.cancel()
        state.queryLines = queried
        state.queryToken &+= 1
        let token = state.queryToken
        let highlighter = highlighter
        let starts = state.lineStarts
        let lengths = state.lineLengths
        state.queryTask = Task { [weak self] in
            let runs: [HighlightRun]
            do {
                runs = try await highlighter.highlights(tree, in: range)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("差分の側のハイライトを求められなかった: \(String(describing: error), privacy: .public)")
                if let self, self.state(side).queryToken == token {
                    self.state(side).queryTask = nil
                    self.state(side).queryLines = nil
                }
                return
            }
            guard let self, !self.isCancelled, !Task.isCancelled else { return }
            let state = self.state(side)
            guard state.queryToken == token else { return }
            state.queryTask = nil
            state.queryLines = nil
            let byLine = Self.splitRuns(runs, lineStarts: starts, lineLengths: lengths, lines: queried)
            for line in queried {
                state.runs[line] = byLine[line]
            }
            state.highlighted.insert(integersIn: queried)
            let changed = IndexSet(integersIn: queried)
            if side == .old {
                self.onChange?(changed, IndexSet())
            } else {
                self.onChange?(IndexSet(), changed)
            }
            // 待っている間にスクロールしていれば、足りない行を続けて求める
            self.requestHighlights(side)
        }
    }

    /// つないだ文字列でのハイライトの区間を、行ごとの区間（行の中の位置）に分ける。複数の行にまたがる区間は行ごとに切り、
    /// 行の間の改行にかかる部分は捨てる。`lines` の外の行は返さない
    nonisolated static func splitRuns(
        _ runs: [HighlightRun], lineStarts: [Int], lineLengths: [Int], lines: Range<Int>
    ) -> [Int: [HighlightRun]] {
        var result: [Int: [HighlightRun]] = [:]
        guard !lineStarts.isEmpty else { return result }
        for run in runs where !run.range.isEmpty {
            // 区間の先頭を含む行（先頭が改行の位置なら、その前の行）
            var line = max(Self.lastIndex(in: lineStarts, notAfter: run.range.lowerBound), lines.lowerBound)
            while line < lines.upperBound, line < lineStarts.count, lineStarts[line] < run.range.upperBound {
                let start = lineStarts[line]
                let end = start + lineLengths[line]
                let lower = max(run.range.lowerBound, start)
                let upper = min(run.range.upperBound, end)
                if lower < upper {
                    result[line, default: []].append(HighlightRun(range: (lower - start)..<(upper - start), kind: run.kind))
                }
                line += 1
            }
        }
        return result
    }

    /// 値が `value` 以下である最後の添字（なければ 0）。`values` は昇順
    private nonisolated static func lastIndex(in values: [Int], notAfter value: Int) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let middle = (low + high) / 2
            if values[middle] <= value {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return max(low - 1, 0)
    }

    // MARK: - 行内差分（DF-02）

    /// 見えている行を含むブロックを求め、見えなくなったブロックの計算を止める
    private func requestInlineDiffs() {
        let needed = Self.blockIndices(in: blocks, visibleOld: visibleOld, visibleNew: visibleNew)
        for (index, task) in inlineTasks where !needed.contains(index) {
            task.cancel()
            inlineTasks[index] = nil
        }
        for index in needed.sorted() where inlineResults[index] == nil && inlineTasks[index] == nil {
            startInlineDiff(index)
        }
    }

    private func startInlineDiff(_ index: Int) {
        let block = blocks[index]
        let old = Array(content.oldLines[block.old])
        let new = Array(content.newLines[block.new])
        let options = inlineOptions
        let inlineDiffer = inlineDiffer
        inlineTasks[index] = Task { [weak self] in
            let result: InlineDiff
            do {
                result = try await inlineDiffer(old, new, options)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("行内差分を求められなかった: \(String(describing: error), privacy: .public)")
                return
            }
            guard let self, !self.isCancelled, !Task.isCancelled, self.inlineOptions == options, self.inlineTasks[index] != nil else { return }
            self.inlineTasks[index] = nil
            self.inlineResults[index] = result
            self.onChange?(IndexSet(integersIn: block.old), IndexSet(integersIn: block.new))
        }
    }

    /// 見えている行の範囲に重なるブロックの番号
    nonisolated static func blockIndices(in blocks: [LineChange], visibleOld: Range<Int>?, visibleNew: Range<Int>?) -> Set<Int> {
        var result = Set<Int>()
        for (keyPath, visible) in [(\LineChange.old, visibleOld), (\LineChange.new, visibleNew)] {
            guard let visible, !visible.isEmpty else { continue }
            // 終わりが見えている範囲の先頭より後の最初のブロックから、始まりが範囲の終わりより前のものまで
            var low = 0
            var high = blocks.count
            while low < high {
                let middle = (low + high) / 2
                if blocks[middle][keyPath: keyPath].upperBound <= visible.lowerBound {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            var index = low
            while index < blocks.count, blocks[index][keyPath: keyPath].lowerBound < visible.upperBound {
                result.insert(index)
                index += 1
            }
        }
        return result
    }

    /// 行を含むブロックの番号
    private nonisolated static func blockIndex(containing line: Int, in blocks: [LineChange], _ keyPath: KeyPath<LineChange, Range<Int>>) -> Int? {
        var low = 0
        var high = blocks.count
        while low < high {
            let middle = (low + high) / 2
            if blocks[middle][keyPath: keyPath].upperBound <= line {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low < blocks.count && blocks[low][keyPath: keyPath].contains(line) ? low : nil
    }

    private static func lines(of blocks: [LineChange], _ keyPath: KeyPath<LineChange, Range<Int>>) -> IndexSet {
        var lines = IndexSet()
        for block in blocks {
            lines.insert(integersIn: block[keyPath: keyPath])
        }
        return lines
    }

    // MARK: - テスト用

    /// 計算中の行内差分のブロック
    var pendingInlineBlocks: Set<Int> { Set(inlineTasks.keys) }
    /// 求め終えた行内差分のブロック
    var computedInlineBlocks: Set<Int> { Set(inlineResults.keys) }
    /// クエリをかけ終えた行
    func highlightedLines(_ side: Side) -> IndexSet { state(side).highlighted }

    /// 実行中の計算が終わるまで待つ（テスト用）。終わった計算が次の計算を始める（パースの後のクエリ）ので、新しい計算がなくなるまで繰り返す
    func waitUntilIdle() async {
        var awaited = Set<Task<Void, Never>>()
        while true {
            let tasks = currentTasks.subtracting(awaited)
            guard !tasks.isEmpty else { return }
            for task in tasks {
                await task.value
            }
            awaited.formUnion(tasks)
        }
    }

    private var currentTasks: Set<Task<Void, Never>> {
        Set([oldSide.parseTask, oldSide.queryTask, newSide.parseTask, newSide.queryTask].compactMap { $0 } + inlineTasks.values)
    }
}
