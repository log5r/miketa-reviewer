import Darwin
import Foundation
import LocalHost
import Testing
import WorkspaceKit

/// ファイル名の索引の作成と検索の性能（設計書 10.3。仕様 NAV-01、NFR-01）。
///
/// `MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests` で動かす。
/// 一時ディレクトリに 10 万ファイル（と、除外する `node_modules` の 1 万ファイル）を作り、終わったら消す。
/// 上限は設計書 10.3 のとおり。各計測は 5 回の中央値で比べる。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
@MainActor
struct FileIndexPerformanceTests {
    /// 索引の作成（走査、正規化、表への挿入）の上限（ミリ秒）。T08 の 10 万ファイルの一覧の読み込み（約 1 秒）の 3 倍
    static let buildLimit = 3_000.0
    /// 1 回の検索の上限（ミリ秒）。入力のたびに走るので、60Hz の 1 フレームに収める
    static let searchLimit = 16.0

    @Test func buildAndSearchOneHundredThousandFiles() async throws {
        let root = try LargeWorkspace.makeNested(prefix: "FileIndexPerformanceTests")
        defer { LargeWorkspace.remove(root) }
        let host = try LocalWorkspaceHost(folder: root)

        // 索引が持つメモリの目安（malloc の使用量の差。計測するだけで、上限とは比べない）
        let before = Self.mallocSizeInUse()
        var index = FileNameIndex(listing: host)
        index.build()
        await index.waitUntilSettled()
        let memory = Double(Self.mallocSizeInUse() - before) / 1_048_576
        print("FileIndexPerformanceTests memory for \(index.fileCount) files: \(twoDecimals(memory)) MiB")

        let build = try await medianMilliseconds {
            index = FileNameIndex(listing: host)
            index.build()
            await index.waitUntilSettled()
        }
        #expect(index.fileCount == LargeWorkspace.fileCount)
        print("FileIndexPerformanceTests build \(index.fileCount) files: \(twoDecimals(build)) ms (limit \(Self.buildLimit))")
        #expect(build <= Self.buildLimit)

        // 1 文字（ほぼすべてが一致）、名前の略語、パスを含むもの、長い語、一致しないもの
        for query in ["e", "fv", "mod7/feat3", "FeatureViewModel", "Settings10View", "zzqx"] {
            var count = 0
            let search = try await medianMilliseconds {
                count = try await index.search(query).count
            }
            print("FileIndexPerformanceTests search \"\(query)\": \(twoDecimals(search)) ms, \(count) results (limit \(Self.searchLimit))")
            #expect(search <= Self.searchLimit, "\(query)")
        }
    }

    // MARK: - 補助

    private static func mallocSizeInUse() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return statistics.size_in_use
    }
}
