import DiffCore
import Foundation
import Testing

/// git との突き合わせ（設計書 8.2、10.1）。
///
/// 固定例は `scripts/make-diff-fixtures.sh` が、このリポジトリ自身の履歴から作る。実行時に git を呼ばない。
struct GitComparisonTests {
    struct Case {
        var oldID: String
        var newID: String
        var path: String
        var added: Int
        var deleted: Int
        /// git の histogram の -U0 のハンク
        var hunks: [LineChange]
    }

    static let directory = Bundle.module.url(forResource: "Fixtures/GitComparison", withExtension: nil)!

    static func loadCases() throws -> [Case] {
        let table = try String(contentsOf: directory.appending(path: "cases.tsv"), encoding: .utf8)
        return table.split(separator: "\n").map { row in
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let hunks = fields[5].split(separator: ";").map { hunk in
                let values = hunk.split(separator: ",").map { Int($0)! }
                // @@ の値は 1 始まりで、行数が 0 のときは直前の行を指す
                func range(_ start: Int, _ count: Int) -> Range<Int> {
                    let lower = count == 0 ? start : start - 1
                    return lower..<(lower + count)
                }
                return LineChange(old: range(values[0], values[1]), new: range(values[2], values[3]))
            }
            return Case(
                oldID: fields[0], newID: fields[1], path: fields[2],
                added: Int(fields[3])!, deleted: Int(fields[4])!, hunks: hunks)
        }
    }

    static func text(_ id: String) throws -> DiffText {
        DiffText(bytes: Array(try Data(contentsOf: directory.appending(path: "blobs/\(id)"))))
    }

    /// git の `--minimal` は、まれに最小でない結果を返す（この固定例では 5 組。動的計画法で確かめた）。
    /// そのような組では、git より少なく、動的計画法の最小と一致することを確かめる
    @Test func myersWithoutLimitMatchesGitMinimalLineCounts() async throws {
        let cases = try Self.loadCases()
        #expect(cases.count > 200)
        var gitNotMinimal = 0
        for item in cases {
            let old = try Self.text(item.oldID), new = try Self.text(item.newID)
            let result = try await LineDiffer.diff(
                from: old, to: new, options: LineDiffOptions(algorithm: .myers, myersCostLimit: nil, timeLimit: nil))
            #expect(applying(result, to: old, producing: new) == new.bytes)
            let added = result.changes.reduce(0) { $0 + $1.new.count }
            let deleted = result.changes.reduce(0) { $0 + $1.old.count }
            if added == item.added, deleted == item.deleted { continue }
            gitNotMinimal += 1
            let common = longestCommonSubsequenceLength(old.lines, new.lines)
            #expect(added == new.lineCount - common && deleted == old.lineCount - common,
                    "\(item.path) \(item.oldID) → \(item.newID)")
            #expect(added + deleted < item.added + item.deleted)
        }
        #expect(gitNotMinimal == 5)
    }

    @Test func histogramAgreementWithGit() async throws {
        let cases = try Self.loadCases()
        var matchingFiles = 0, gitHunks = 0, matchingHunks = 0, sameLineCounts = 0
        for item in cases {
            let old = try Self.text(item.oldID), new = try Self.text(item.newID)
            let result = try await LineDiffer.diff(from: old, to: new, options: LineDiffOptions(timeLimit: nil))
            #expect(applying(result, to: old, producing: new) == new.bytes)
            #expect(result.approximation == nil)
            if result.changes == item.hunks { matchingFiles += 1 }
            let ours = Set(result.changes)
            gitHunks += item.hunks.count
            matchingHunks += item.hunks.count { ours.contains($0) }
            let added = result.changes.reduce(0) { $0 + $1.new.count }
            let deleted = result.changes.reduce(0) { $0 + $1.old.count }
            let gitAdded = item.hunks.reduce(0) { $0 + $1.new.count }
            let gitDeleted = item.hunks.reduce(0) { $0 + $1.old.count }
            if added == gitAdded, deleted == gitDeleted { sameLineCounts += 1 }
        }
        let fileRate = Double(matchingFiles) / Double(cases.count)
        let hunkRate = Double(matchingHunks) / Double(gitHunks)
        print("""
            GitComparisonTests histogram: files \(matchingFiles)/\(cases.count) \
            (\(String(format: "%.1f", fileRate * 100))%), hunks \(matchingHunks)/\(gitHunks) \
            (\(String(format: "%.1f", hunkRate * 100))%), same line counts \(sameLineCounts)/\(cases.count)
            """)
    }
}
