import Foundation
import SwiftTreeSitter

/// パースとハイライトのクエリ（設計書 8.3）。エディタ、差分ビューア、会話のコードブロックで共有する。
///
/// どのメソッドもメインアクターの外で動き、キャンセルできる。投げるのは `SyntaxError` と `CancellationError` だけ。
public protocol SyntaxHighlighting: Sendable {
    /// `text` 全体をパースする。
    @concurrent func parse(_ text: String, language: LanguageID) async throws -> SyntaxTree
    /// `tree` の文書に `edit` を行った結果が `newText` であるとして、増分でパースし直す。
    @concurrent func reparse(_ tree: SyntaxTree, edit: TextEdit, newText: String) async throws -> SyntaxTree
    /// `range`（UTF-16 単位）の中のハイライト。結果は位置の順で重ならず、`range` の外を含まない。
    @concurrent func highlights(_ tree: SyntaxTree, in range: Range<Int>) async throws -> [HighlightRun]
}

/// tree-sitter による `SyntaxHighlighting` の実装。状態を持たないので、いくつ作ってもよい。
///
/// - パーサは呼び出しごとに作り、共有しない。
/// - パースは短い時間で区切って進め（tree-sitter のタイムアウトで止めて同じ引数で再開する）、区切りごとに
///   キャンセルを確かめる。
/// - 言語の文法とコンパイル済みのクエリは `LanguageRegistry` が読み込んで共有する（クエリは読むだけ）。
public struct SyntaxHighlighter: SyntaxHighlighting {
    /// パースを区切る間隔の既定値。キャンセルに応じるまでの遅れの上限の目安
    static let defaultParseSlice: TimeInterval = 0.005
    /// tree-sitter に 1 回に渡す長さ（バイト）
    static let readChunkBytes = 64 * 1024
    /// クエリの結果を何件ごとにキャンセルを確かめるか
    static let matchesPerCancellationCheck = 512

    /// キャンセルを確かめる直前に呼ぶ（テスト用。処理が途中まで進んでからキャンセルするため）
    let cancellationCheckpoint: (@Sendable () -> Void)?
    /// パースを区切る間隔（テストでは短くして、止めたパースの再開を確かめる）
    let parseSlice: TimeInterval

    public init() {
        cancellationCheckpoint = nil
        parseSlice = Self.defaultParseSlice
    }

    /// `cancellationCheckpoint` は、パースの区切りごとと、クエリの結果を一定の件数ごとにキャンセルを確かめる直前に呼ぶ
    init(parseSlice: TimeInterval = defaultParseSlice, cancellationCheckpoint: (@Sendable () -> Void)? = nil) {
        self.cancellationCheckpoint = cancellationCheckpoint
        self.parseSlice = parseSlice
    }

    @concurrent public func parse(_ text: String, language: LanguageID) async throws -> SyntaxTree {
        let loaded = try LanguageRegistry.load(language)
        try Task.checkCancellation()
        let units = Array(text.utf16)
        let newlines = NewlineIndex(units: units)
        let tree = try Self.runParser(loaded, units: units, oldTree: nil, slice: parseSlice, checkpoint: cancellationCheckpoint)
        return SyntaxTree(
            language: language, text: text, utf16Length: units.count, tree: tree, newlines: newlines,
            changedRanges: units.isEmpty ? [] : [0..<units.count]
        )
    }

    @concurrent public func reparse(_ tree: SyntaxTree, edit: TextEdit, newText: String) async throws -> SyntaxTree {
        let loaded = try LanguageRegistry.load(tree.language)
        try Task.checkCancellation()
        let units = Array(newText.utf16)
        guard edit.range.upperBound <= tree.utf16Length,
              units.count == tree.utf16Length + edit.changeInLength
        else {
            throw SyntaxError.editOutOfBounds
        }
        let newRange = edit.newRange
        var newlines = tree.newlines
        let startPoint = newlines.point(at: edit.range.lowerBound)
        let oldEndPoint = newlines.point(at: edit.range.upperBound)
        let inserted = NewlineIndex(units: units[newRange], startingAt: newRange.lowerBound).offsets
        newlines.replace(edit.range, replacementLength: edit.replacementLength, inserted: inserted)
        let inputEdit = InputEdit(
            startByte: edit.range.lowerBound * 2,
            oldEndByte: edit.range.upperBound * 2,
            newEndByte: newRange.upperBound * 2,
            startPoint: startPoint,
            oldEndPoint: oldEndPoint,
            newEndPoint: newlines.point(at: newRange.upperBound)
        )
        guard let editedTree = try tree.workingCopy().edit(inputEdit) else {
            throw SyntaxError.grammarUnavailable(tree.language)
        }
        let newTree = try Self.runParser(loaded, units: units, oldTree: editedTree, slice: parseSlice, checkpoint: cancellationCheckpoint)
        return SyntaxTree(
            language: tree.language, text: newText, utf16Length: units.count, tree: newTree, newlines: newlines,
            changedRanges: Self.changedRanges(from: editedTree, to: newTree, length: units.count)
        )
    }

    @concurrent public func highlights(_ tree: SyntaxTree, in range: Range<Int>) async throws -> [HighlightRun] {
        let range = range.clamped(to: 0..<tree.utf16Length)
        guard !range.isEmpty else { return [] }
        let loaded = try LanguageRegistry.load(tree.language)
        let workingTree = try tree.workingCopy()
        let cursor = loaded.highlightQuery.execute(in: workingTree)
        cursor.setByteRange(range: UInt32(range.lowerBound * 2)..<UInt32(range.upperBound * 2))
        let context = Predicate.Context(string: tree.text)

        var captures: [HighlightPainter.Capture] = []
        var matchCount = 0
        while let match = cursor.next() {
            matchCount += 1
            if matchCount % Self.matchesPerCancellationCheck == 0 {
                cancellationCheckpoint?()
                try Task.checkCancellation()
            }
            if !match.predicates.isEmpty, !match.allowed(in: context) { continue }
            for capture in match.captures {
                guard capture.index < loaded.captureKinds.count,
                      let kind = loaded.captureKinds[capture.index]
                else { continue }
                let bytes = capture.node.byteRange
                let captureRange = (Int(bytes.lowerBound) / 2)..<(Int(bytes.upperBound) / 2)
                let clipped = captureRange.clamped(to: range)
                guard !clipped.isEmpty else { continue }
                captures.append(HighlightPainter.Capture(
                    range: clipped, length: captureRange.count, kind: kind, patternIndex: match.patternIndex
                ))
            }
        }
        try Task.checkCancellation()
        return try HighlightPainter.runs(for: captures, in: range, precedence: loaded.precedence)
    }

    /// 編集を当てた前の木と新しい木の間で、構文が変わった範囲（UTF-16 単位）。位置の順で、重なりと隣接をまとめる
    private static func changedRanges(from editedTree: Tree, to newTree: Tree, length: Int) -> [Range<Int>] {
        let ranges = editedTree.changedRanges(from: newTree)
            .map { range in
                let lower = min(Int(range.bytes.lowerBound) / 2, length)
                let upper = min((Int(range.bytes.upperBound) + 1) / 2, length)
                return lower..<max(lower, upper)
            }
            .filter { !$0.isEmpty }
            .sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    // MARK: - パーサ

    /// `units`（UTF-16）をパースする。`oldTree` は編集を反映済みの前の木（増分パース）。
    /// `checkpoint` は区切りごとにキャンセルを確かめる直前に呼ぶ（テスト用）。
    private static func runParser(
        _ loaded: LanguageRegistry.LoadedLanguage, units: [UInt16], oldTree: Tree?, slice: TimeInterval,
        checkpoint: (@Sendable () -> Void)?
    ) throws -> Tree {
        let parser = Parser()
        do {
            try parser.setLanguage(loaded.language)
        } catch {
            throw SyntaxError.grammarUnavailable(loaded.id)
        }
        parser.timeout = slice
        let byteCount = units.count * 2
        let read: Parser.ReadBlock = { byteOffset, _ in
            guard byteOffset < byteCount else { return nil }
            let length = min(readChunkBytes, byteCount - byteOffset)
            return units.withUnsafeBytes { Data(bytes: $0.baseAddress! + byteOffset, count: length) }
        }
        // タイムアウトで止まったら（nil）、同じ引数で呼ぶと続きから再開する
        while true {
            checkpoint?()
            if Task.isCancelled {
                parser.reset()
                throw CancellationError()
            }
            if let result = parser.parse(tree: oldTree, readBlock: read) {
                guard let tree = result.copy() else { throw SyntaxError.grammarUnavailable(loaded.id) }
                return tree
            }
        }
    }
}
