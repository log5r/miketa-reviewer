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

    static let fileCount = 100_000

    @Test func buildAndSearchOneHundredThousandFiles() async throws {
        let root = try Self.makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try LocalWorkspaceHost(folder: root)

        // 索引が持つメモリの目安（malloc の使用量の差。計測するだけで、上限とは比べない）
        let before = Self.mallocSizeInUse()
        var index = FileNameIndex(listing: host)
        index.build()
        await index.waitUntilSettled()
        let memory = Double(Self.mallocSizeInUse() - before) / 1_048_576
        print("FileIndexPerformanceTests memory for \(index.fileCount) files: \(format(memory)) MiB")

        let build = try await median {
            index = FileNameIndex(listing: host)
            index.build()
            await index.waitUntilSettled()
        }
        #expect(index.fileCount == Self.fileCount)
        print("FileIndexPerformanceTests build \(index.fileCount) files: \(format(build)) ms (limit \(Self.buildLimit))")
        #expect(build <= Self.buildLimit)

        // 1 文字（ほぼすべてが一致）、名前の略語、パスを含むもの、長い語、一致しないもの
        for query in ["e", "fv", "mod7/feat3", "FeatureViewModel", "Settings10View", "zzqx"] {
            var count = 0
            let search = try await median {
                count = try await index.search(query).count
            }
            print("FileIndexPerformanceTests search \"\(query)\": \(format(search)) ms, \(count) results (limit \(Self.searchLimit))")
            #expect(search <= Self.searchLimit, "\(query)")
        }
    }

    // MARK: - 補助

    /// 10 万ファイルのワークスペース。20 × 50 のディレクトリに 100 ずつ。名前はよくある Swift のファイル名に似せる
    static func makeWorkspace() throws -> URL {
        let root = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "FileIndexPerformanceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let kinds = ["View", "ViewModel", "Controller", "Store", "Tests", "Model", "Service", "Cell", "Helper", "Router"]
        let features = ["Settings", "Feature", "Profile", "Search", "Editor", "Session", "Account", "Timeline", "Upload", "Inbox"]
        var created = 0
        for module in 0..<20 {
            for feature in 0..<50 {
                let directory = root.appending(path: "Mod\(module)/Feat\(feature)/Sources", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for file in 0..<100 {
                    let name = "\(features[(feature + file) % features.count])\(file)\(kinds[file % kinds.count]).swift"
                    try touch(directory.appending(path: name).path(percentEncoded: false))
                    created += 1
                }
            }
        }
        precondition(created == fileCount)
        // 除外するディレクトリ（索引に入らない）
        for package in 0..<100 {
            let directory = root.appending(path: "node_modules/pkg\(package)/lib", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in 0..<100 {
                try touch(directory.appending(path: "index\(file).js").path(percentEncoded: false))
            }
        }
        return root
    }

    private static func mallocSizeInUse() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return statistics.size_in_use
    }

    private static func touch(_ path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
    }

    private func format(_ milliseconds: Double) -> String {
        String(format: "%.2f", milliseconds)
    }

    /// 5 回測った中央値（ミリ秒）
    private func median(_ body: () async throws -> Void) async throws -> Double {
        let clock = ContinuousClock()
        var samples: [Double] = []
        for _ in 0..<5 {
            let start = clock.now
            try await body()
            let elapsed = clock.now - start
            samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
        }
        return samples.sorted()[samples.count / 2]
    }
}
