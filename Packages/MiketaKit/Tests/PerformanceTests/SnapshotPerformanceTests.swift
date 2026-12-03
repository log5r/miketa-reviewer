import Foundation
import GitCLI
import GitKit
import ProcessKit
import Testing

/// 破棄の前のスナップショットの記録の性能（T36。設計書 5.4、10.3。仕様 10.7、NFR-07）。
///
/// 10 万ファイルを追跡するリポジトリで、数個の変更と未追跡ファイルがあるときに記録する。
/// 上限は仕様 10.7 の実測（0.24 秒）の 3 倍。各計測は 5 回の中央値で比べる。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
struct SnapshotPerformanceTests {
    /// 記録の上限（ミリ秒）
    static let recordLimit = 720.0

    private static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    private static let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    @Test func recordInOneHundredThousandFileRepository() async throws {
        let root = try LargeWorkspace.makeNested(prefix: "SnapshotPerformanceTests")
        defer { LargeWorkspace.remove(root) }
        let environment = ProcessEnvironment([
            "PATH": Self.searchPath,
            "HOME": root.path(percentEncoded: false),
            "GIT_AUTHOR_NAME": "Miketa",
            "GIT_AUTHOR_EMAIL": "miketa@example.com",
            "GIT_COMMITTER_NAME": "Miketa",
            "GIT_COMMITTER_EMAIL": "miketa@example.com",
        ])
        let git = try await GitRepositoryExecutor.locateGit(override: nil, environment: environment).url
        var configuration = GitRepositoryExecutor.Configuration()
        configuration.environmentOverrides = Self.isolation
        let setup = GitRepositoryExecutor(repository: root, git: git, environment: environment, configuration: configuration)
        for arguments in [["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "-m", "base"]] {
            var command = GitCommand(arguments, access: .write)
            command.timeout = nil
            _ = try await setup.run(command)
        }
        // 変更 10 個と未追跡 10 個（1 ターン分の目安。仕様 10.7）
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false))
            .filter { !$0.hasPrefix(".git") && $0.hasSuffix(".swift") }
            .prefix(10)
        for path in files {
            try Data("changed\n".utf8).write(to: root.appending(path: path))
        }
        for number in 0..<10 {
            try Data("new \(number)\n".utf8).write(to: root.appending(path: "new-\(number).txt"))
        }
        let repository = try #require(try await GitRepository.open(
            folder: root, git: git, environment: environment, configuration: configuration
        ))
        // キャッシュを温める（仕様 10.7 の実測と同じ条件）
        _ = try await repository.status(includeIgnored: false)

        var snapshot: Snapshot?
        let record = try await medianMilliseconds {
            snapshot = try await repository.record(.preDiscard, scope: .local)
        }
        #expect(snapshot?.excluded == [])
        print("SnapshotPerformanceTests record \(LargeWorkspace.fileCount) files: \(twoDecimals(record)) ms (limit \(Self.recordLimit))")
        #expect(record <= Self.recordLimit)
    }
}
