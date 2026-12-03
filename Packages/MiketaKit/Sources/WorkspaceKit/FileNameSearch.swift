import Foundation

/// クイックオープンの候補（設計 2.5）
public struct FileNameMatch: Sendable, Hashable, Identifiable {
    /// 開くファイル（保存された名前の形）
    public let path: WorkspacePath
    /// 表示する名前（NFC）
    public let name: String
    /// 表示する親のディレクトリの相対パス（NFC）。ルートでは空
    public let directory: String
    /// `name` の中で一致した範囲（UTF-16 の位置。`NSRange` にそのまま使える）
    public let nameHighlights: [Range<Int>]
    /// `directory` の中で一致した範囲（UTF-16 の位置）
    public let directoryHighlights: [Range<Int>]
    /// 点（高いほど上）
    public let score: Int

    public var id: WorkspacePath { path }
}

/// ファイル名のあいまい検索（設計 2.5）。純粋な関数で、索引の写しに対して行う。
///
/// - 名前の中で検索語が一致すれば「名前の一致」として、名前だけで点を求め、`nameMatchBonus` を足す。
///   名前で一致しなければ、パス全体（`親/名前`）で点を求める。そのため、名前の一致は常にパスだけの一致より上に来る
/// - 名前が検索語と同じなら `exactNameBonus`、拡張子を除いた名前が同じなら `exactStemBonus` を足す
/// - 同じ点なら、名前の短いもの、パスの短いもの、パスの UTF-16 の順
/// - 候補は `limit` 件まで
public enum FileNameSearch {
    /// 候補の数の上限の既定値
    public static let defaultLimit = 100

    static let nameMatchBonus = 100_000
    static let exactNameBonus = 2_000
    static let exactStemBonus = 1_000

    /// 1 つの Task が受け持つファイルの数の目安
    static let filesPerTask = 8_192
    /// キャンセルを確かめる間隔（ファイルの数）
    static let cancellationCheckInterval = 1_024

    /// `text` に一致するファイルを、順位の高い順に `limit` 件まで返す。検索語が空なら空。
    ///
    /// メインアクターの外で、ファイルを分けて並行に調べる。キャンセルされたら `CancellationError` を投げる
    @concurrent
    public static func search(_ text: String, in snapshot: FileNameIndexSnapshot, limit: Int = defaultLimit) async throws -> [FileNameMatch] {
        guard let query = FuzzyQuery(text), limit > 0 else { return [] }
        let total = snapshot.files.count
        let taskCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, total / filesPerTask))
        var ranked: [Ranked]
        if taskCount == 1 {
            ranked = try rank(query, in: snapshot, slots: 0..<total, limit: limit)
        } else {
            let size = (total + taskCount - 1) / taskCount
            ranked = try await withThrowingTaskGroup(of: [Ranked].self) { group in
                for start in stride(from: 0, to: total, by: size) {
                    let range = start..<min(start + size, total)
                    group.addTask { try rank(query, in: snapshot, slots: range, limit: limit) }
                }
                var merged: [Ranked] = []
                for try await part in group { merged += part }
                return merged
            }
        }
        try Task.checkCancellation()
        ranked.sort { precedes($0, $1, in: snapshot) }
        if ranked.count > limit { ranked.removeSubrange(limit...) }
        var scratch = FuzzyMatcher.Scratch()
        return ranked.compactMap { makeMatch($0, query: query, snapshot: snapshot, scratch: &scratch) }
    }

    /// 同期版（テスト用）。`search` と同じ結果を返す
    static func searchSynchronously(_ text: String, in snapshot: FileNameIndexSnapshot, limit: Int = defaultLimit) throws -> [FileNameMatch] {
        guard let query = FuzzyQuery(text), limit > 0 else { return [] }
        var ranked = try rank(query, in: snapshot, slots: 0..<snapshot.files.count, limit: limit)
        ranked.sort { precedes($0, $1, in: snapshot) }
        var scratch = FuzzyMatcher.Scratch()
        return ranked.compactMap { makeMatch($0, query: query, snapshot: snapshot, scratch: &scratch) }
    }

    // MARK: - 1 つの候補の点

    /// 候補の評価
    struct Evaluation: Equatable {
        var score: Int
        /// 名前の中で一致したか
        var inName: Bool
        /// 一致した位置。`inName` なら名前の中、そうでなければ `親/名前` の中（UTF-16）
        var positions: [Int]
    }

    /// 名前（NFC の UTF-16）と親のディレクトリ（NFC の UTF-16、ルートなら空）の候補を評価する。一致しなければ nil
    static func evaluate(
        _ query: FuzzyQuery, name: [UInt16], directory: [UInt16], wantsPositions: Bool, scratch: inout FuzzyMatcher.Scratch
    ) -> Evaluation? {
        // まず部分列かだけを安く確かめる（ほとんどの候補はここで落ちる）
        guard isSubsequence(query.folded, ofDirectory: directory, name: name) else { return nil }
        if FuzzyMatcher.isSubsequence(query.folded, of: name),
           let alignment = FuzzyMatcher.align(query, in: name, wantsPositions: wantsPositions, scratch: &scratch) {
            var score = alignment.score + nameMatchBonus
            if foldedEquals(name, query.folded) {
                score += exactNameBonus
            } else if let dot = name.lastIndex(of: 0x2E), dot > 0, foldedEquals(name[..<dot], query.folded) {
                score += exactStemBonus
            }
            return Evaluation(score: score, inName: true, positions: alignment.positions)
        }
        scratch.path.removeAll(keepingCapacity: true)
        if !directory.isEmpty {
            scratch.path.append(contentsOf: directory)
            scratch.path.append(FuzzyText.slash)
        }
        scratch.path.append(contentsOf: name)
        let path = scratch.path
        guard let alignment = FuzzyMatcher.align(query, in: path, wantsPositions: wantsPositions, scratch: &scratch) else { return nil }
        return Evaluation(score: alignment.score, inName: false, positions: alignment.positions)
    }

    /// `query` が `directory/name` の部分列か（連結した配列を作らずに確かめる）
    private static func isSubsequence(_ query: [UInt16], ofDirectory directory: [UInt16], name: [UInt16]) -> Bool {
        var index = 0
        let count = query.count
        for unit in directory where FuzzyText.fold(unit) == query[index] {
            index += 1
            if index == count { return true }
        }
        if !directory.isEmpty, query[index] == FuzzyText.slash {
            index += 1
            if index == count { return true }
        }
        for unit in name where FuzzyText.fold(unit) == query[index] {
            index += 1
            if index == count { return true }
        }
        return false
    }

    private static func foldedEquals(_ units: some Collection<UInt16>, _ folded: [UInt16]) -> Bool {
        units.count == folded.count && zip(units, folded).allSatisfy { FuzzyText.fold($0) == $1 }
    }

    // MARK: - 順位

    /// 順位を付けた候補（写しの位置で指す）
    struct Ranked: Sendable {
        let score: Int
        let slot: Int32
        let nameLength: Int32
        let pathLength: Int32
    }

    /// `a` が `b` より上か
    static func precedes(_ a: Ranked, _ b: Ranked, in snapshot: FileNameIndexSnapshot) -> Bool {
        if a.score != b.score { return a.score > b.score }
        if a.nameLength != b.nameLength { return a.nameLength < b.nameLength }
        if a.pathLength != b.pathLength { return a.pathLength < b.pathLength }
        let fileA = snapshot.files[Int(a.slot)]!
        let fileB = snapshot.files[Int(b.slot)]!
        let directoryA = snapshot.directories[Int(fileA.directory)]!.units
        let directoryB = snapshot.directories[Int(fileB.directory)]!.units
        if directoryA != directoryB { return directoryA.lexicographicallyPrecedes(directoryB) }
        if fileA.units != fileB.units { return fileA.units.lexicographicallyPrecedes(fileB.units) }
        return a.slot < b.slot
    }

    /// `slots` の範囲のファイルから、上位 `limit` 件（順不同）
    static func rank(_ query: FuzzyQuery, in snapshot: FileNameIndexSnapshot, slots: Range<Int>, limit: Int) throws -> [Ranked] {
        var scratch = FuzzyMatcher.Scratch()
        var top: [Ranked] = []
        top.reserveCapacity(limit)
        /// `top` が埋まっているときの最下位の位置
        var worst = 0
        for slot in slots {
            if (slot - slots.lowerBound) % cancellationCheckInterval == 0 { try Task.checkCancellation() }
            guard let file = snapshot.files[slot], let directory = snapshot.directories[Int(file.directory)] else { continue }
            guard let evaluation = evaluate(query, name: file.units, directory: directory.units, wantsPositions: false, scratch: &scratch)
            else { continue }
            let candidate = Ranked(
                score: evaluation.score,
                slot: Int32(slot),
                nameLength: Int32(file.units.count),
                pathLength: Int32(directory.units.count + file.units.count)
            )
            if top.count < limit {
                top.append(candidate)
                if top.count == limit { worst = worstIndex(of: top, in: snapshot) }
            } else if precedes(candidate, top[worst], in: snapshot) {
                top[worst] = candidate
                worst = worstIndex(of: top, in: snapshot)
            }
        }
        return top
    }

    private static func worstIndex(of ranked: [Ranked], in snapshot: FileNameIndexSnapshot) -> Int {
        var worst = 0
        for index in ranked.indices.dropFirst() where precedes(ranked[worst], ranked[index], in: snapshot) {
            worst = index
        }
        return worst
    }

    // MARK: - 候補の組み立て

    private static func makeMatch(
        _ ranked: Ranked, query: FuzzyQuery, snapshot: FileNameIndexSnapshot, scratch: inout FuzzyMatcher.Scratch
    ) -> FileNameMatch? {
        guard let file = snapshot.files[Int(ranked.slot)], let directory = snapshot.directories[Int(file.directory)],
              let evaluation = evaluate(query, name: file.units, directory: directory.units, wantsPositions: true, scratch: &scratch)
        else { return nil }
        var nameHighlights: [Range<Int>] = []
        var directoryHighlights: [Range<Int>] = []
        if evaluation.inName {
            nameHighlights = ranges(of: evaluation.positions)
        } else {
            let directoryLength = directory.units.count
            let nameStart = directoryLength == 0 ? 0 : directoryLength + 1
            directoryHighlights = ranges(of: evaluation.positions.filter { $0 < directoryLength })
            nameHighlights = ranges(of: evaluation.positions.filter { $0 >= nameStart }.map { $0 - nameStart })
        }
        return FileNameMatch(
            path: snapshot.path(of: file),
            name: String(decoding: file.units, as: UTF16.self),
            directory: String(decoding: directory.units, as: UTF16.self),
            nameHighlights: nameHighlights,
            directoryHighlights: directoryHighlights,
            score: evaluation.score
        )
    }

    /// 昇順の位置を、連続した範囲にまとめる
    static func ranges(of positions: [Int]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for position in positions {
            if let last = result.last, last.upperBound == position {
                result[result.count - 1] = last.lowerBound..<(position + 1)
            } else {
                result.append(position..<(position + 1))
            }
        }
        return result
    }
}
