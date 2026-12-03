import Foundation
import GitCLI
import GitKit
import ProcessKit
import Testing
import WorkspaceKit

/// git の一覧からのファイル名の索引の作成（T41。設計書 2.5、10.3。仕様 NAV-01、NFR-01）。
///
/// 10 万ファイルを追跡するリポジトリ（`node_modules` の 1 万ファイルは無視する）で、`ls-files` の一覧の読み取り、
/// ワークスペースのパスへの変換、表の作成までを測る。上限は走査からの作成（T20）と同じ 3 秒。各計測は 5 回の中央値で比べる。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
@MainActor
struct GitFileIndexPerformanceTests {
    /// 作成の上限（ミリ秒）。`FileIndexPerformanceTests.buildLimit` と同じ
    static let buildLimit = 3_000.0

    private static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    private static let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    @Test func buildFromGitListingOfOneHundredThousandFiles() async throws {
        let root = try LargeWorkspace.makeNested(prefix: "GitFileIndexPerformanceTests")
        defer { LargeWorkspace.remove(root) }
        try Data("node_modules/\n".utf8).write(to: root.appending(path: ".gitignore"))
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
        let repository = try #require(try await GitRepository.open(
            folder: root, git: git, environment: environment, configuration: configuration
        ))
        let mapping = try #require(RepositoryPathMapping(workspaceRoot: root, workTree: root))
        let list: GitFileListing = {
            try await repository.listFiles().compactMap(mapping.workspacePath(for:))
        }
        // キャッシュを温める
        _ = try await list()

        var index = FileNameIndex(listing: EmptyListing())
        let build = try await medianMilliseconds {
            index = FileNameIndex(listing: EmptyListing())
            index.listFromGit(list)
            await index.waitUntilSettled()
        }
        // 10 万ファイルと .gitignore
        #expect(index.fileCount == LargeWorkspace.fileCount + 1)
        print("GitFileIndexPerformanceTests build \(index.fileCount) files: \(twoDecimals(build)) ms (limit \(Self.buildLimit))")
        #expect(build <= Self.buildLimit)
    }
}

/// 何も返さない一覧（git の一覧の索引は走査しない）
private struct EmptyListing: FileListing {
    func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry] { [] }
    func entry(at path: WorkspacePath) async throws -> FileEntry? { nil }
    func walk(from path: WorkspacePath, skippingDirectoriesNamed: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
