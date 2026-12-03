import Darwin
import Foundation
import GitCLI
import GitKit
import ProcessKit
import Testing

/// 一時ディレクトリに作る、ユーザーとシステムの git の設定を読まないリポジトリ（設計書 10.1、計画 2 の T32）。
///
/// 以後の `GitCLITests` の結合テストが共通に使う。`HOME` と `XDG_CONFIG_HOME` を一時ディレクトリにし、
/// `GIT_CONFIG_GLOBAL=/dev/null` と `GIT_CONFIG_NOSYSTEM=1` を `environmentOverrides` で渡す
/// （`GitRepositoryExecutor` は継承した `GIT_CONFIG_*` を除くため）。作者とコミッタと日時も固定する。
struct TemporaryRepository {
    /// テストの全体を置くディレクトリ。`url` と `home` はこの下にある
    let root: URL
    /// ワークツリーのルート
    let url: URL
    /// 一時の HOME
    let home: URL
    /// 実行する git
    let git: URL

    /// シェルの環境の代わり
    var shellEnvironment: ProcessEnvironment {
        ProcessEnvironment([
            "PATH": Self.searchPath,
            "HOME": home.path(percentEncoded: false),
            "XDG_CONFIG_HOME": home.appending(path: ".config").path(percentEncoded: false),
            "GIT_AUTHOR_NAME": "Miketa",
            "GIT_AUTHOR_EMAIL": "miketa@example.com",
            "GIT_COMMITTER_NAME": "Miketa",
            "GIT_COMMITTER_EMAIL": "miketa@example.com",
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
        ])
    }

    /// ユーザーとシステムの設定を読まないための変数
    static let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

    /// 一時ディレクトリにリポジトリを作り、`body` の後に消す
    static func with<T>(
        initialCommit: Bool = true,
        _ body: (TemporaryRepository) async throws -> T
    ) async throws -> T {
        let root = URL(filePath: NSTemporaryDirectory())
            .appending(path: "GitCLITests-\(UUID().uuidString)", directoryHint: .isDirectory)
        // 一時ディレクトリのシンボリックリンク（/var → /private/var）を解決して、git の出力と比べられるようにする
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let resolvedRoot = URL(filePath: realpath(root.path(percentEncoded: false), nil).map {
            defer { free($0) }
            return String(cString: $0)
        } ?? root.path(percentEncoded: false), directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }

        let home = resolvedRoot.appending(path: "home", directoryHint: .isDirectory)
        let url = resolvedRoot.appending(path: "repo", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let repository = TemporaryRepository(root: resolvedRoot, url: url, home: home, git: try await locateGit())
        try await repository.git(["init", "-q", "-b", "main"])
        if initialCommit {
            try repository.write("README.md", "hello\n")
            try await repository.git(["add", "README.md"])
            try await repository.git(["commit", "-q", "-m", "initial"])
        }
        return try await body(repository)
    }

    /// テストで使う git。PATH から探す
    static func locateGit() async throws -> URL {
        let located = try await GitRepositoryExecutor.locateGit(
            override: nil,
            environment: ProcessEnvironment(["PATH": searchPath])
        )
        return located.url
    }

    /// このリポジトリの executor
    func makeExecutor(
        git: URL? = nil,
        environment: ProcessEnvironment? = nil,
        runner: any ProcessRunning = ProcessRunner(),
        configure: (inout GitRepositoryExecutor.Configuration) -> Void = { _ in }
    ) -> GitRepositoryExecutor {
        var configuration = GitRepositoryExecutor.Configuration()
        configuration.environmentOverrides = Self.isolation
        configure(&configuration)
        return GitRepositoryExecutor(
            repository: url,
            git: git ?? self.git,
            environment: environment ?? shellEnvironment,
            runner: runner,
            configuration: configuration
        )
    }

    /// このリポジトリ（またはその中のフォルダ）を `GitRepository` として開く
    func open(_ folder: URL? = nil, runner: any ProcessRunning = ProcessRunner()) async throws -> GitRepository? {
        var configuration = GitRepositoryExecutor.Configuration()
        configuration.environmentOverrides = Self.isolation
        return try await GitRepository.open(
            folder: folder ?? url,
            git: git,
            environment: shellEnvironment,
            runner: runner,
            configuration: configuration
        )
    }

    /// 準備のための git の実行。0 以外で終わったら投げる
    @discardableResult
    func git(_ arguments: [String], input: Data? = nil, in directory: URL? = nil) async throws -> String {
        let result = try await gitResult(arguments, input: input, in: directory)
        guard result.isSuccess else {
            throw SetupError.gitFailed(arguments, String(decoding: result.standardError, as: UTF8.self))
        }
        return String(decoding: result.standardOutput, as: UTF8.self)
    }

    /// 準備のための git の実行。失敗しても投げない（競合を起こすときなど）
    func gitResult(_ arguments: [String], input: Data? = nil, in directory: URL? = nil) async throws -> CommandResult {
        var environment = shellEnvironment
        for (name, value) in Self.isolation {
            environment[name] = value
        }
        let spec = CommandSpec(
            executable: git,
            arguments: arguments,
            environment: environment,
            workingDirectory: directory ?? url,
            standardInput: input
        )
        return try await ProcessRunner().run(spec)
    }

    /// ワークツリーにファイルを書く
    func write(_ path: String, _ contents: String) throws {
        try write(path, Data(contents.utf8))
    }

    /// ワークツリーにバイト列を書く
    func write(_ path: String, _ contents: Data) throws {
        let file = url.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: file)
    }

    /// git ディレクトリの中のパス
    func gitDirectory(_ path: String) -> URL {
        url.appending(path: ".git").appending(path: path)
    }

    /// テストの外に置く実行ファイル（偽の git など）を書く
    func writeExecutable(_ name: String, _ script: String) throws -> URL {
        let file = root.appending(path: name)
        try Data(script.utf8).write(to: file)
        chmod(file.path(percentEncoded: false), 0o755)
        return file
    }

    enum SetupError: Error {
        case gitFailed([String], String)
    }
}
