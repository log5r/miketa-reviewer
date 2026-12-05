import Foundation
import GitCLI
import GitKit
@testable import LocalHost
import ProcessKit
import Synchronization
import Testing
import WorkspaceKit

/// ローカルのホストの Git の口と、git ディレクトリの監視（T34。設計 3.4、3.5、仕様 WS-06、WS-07、NFR-11）。
///
/// 一時ディレクトリに実際のリポジトリを作る。ユーザーとシステムの git の設定は読まない（設計 10.1）。
@MainActor
struct LocalGitIntegrationTests {
    private static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    private static let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    private let dir: TemporaryDirectory
    /// 実体のパス（`/private/var/…`）
    private let base: String

    init() throws {
        dir = try TemporaryDirectory()
        base = try WorkspaceID.normalizedPath(of: dir.url)
        dir.makeDirectory("home")
    }

    /// シェルの環境の代わり
    private var environment: [String: String] {
        [
            "PATH": Self.searchPath,
            "HOME": base + "/home",
            "XDG_CONFIG_HOME": base + "/home/.config",
            "GIT_AUTHOR_NAME": "Miketa",
            "GIT_AUTHOR_EMAIL": "miketa@example.com",
            "GIT_COMMITTER_NAME": "Miketa",
            "GIT_COMMITTER_EMAIL": "miketa@example.com",
        ]
    }

    /// 準備のための git。ユーザーの設定を読まない
    @discardableResult
    private func git(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory)
        process.environment = environment.merging(Self.isolation) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SetupError.gitFailed(arguments) }
        return String(decoding: data, as: UTF8.self)
    }

    private enum SetupError: Error {
        case gitFailed([String])
    }

    /// `relative` にリポジトリを作り、最初のコミットをする
    private func makeRepository(_ relative: String) throws -> String {
        dir.makeDirectory(relative)
        let path = base + "/" + relative
        try git(["init", "-q", "-b", "main"], in: path)
        dir.write(relative + "/README.md", "hello\n")
        try git(["add", "README.md"], in: path)
        try git(["commit", "-q", "-m", "initial"], in: path)
        return path
    }

    private func makeHost(
        _ path: String, git: Bool = true, gitOverride: @escaping @Sendable () async -> URL? = { nil }
    ) throws -> LocalWorkspaceHost {
        var executor = GitRepositoryExecutor.Configuration()
        executor.environmentOverrides = Self.isolation
        let configuration = LocalGitConfiguration(
            shellEnvironment: ShellEnvironment(fixed: ProcessEnvironment(environment)),
            gitOverride: gitOverride,
            executor: executor
        )
        return try LocalWorkspaceHost(folder: URL(filePath: path, directoryHint: .isDirectory), git: git ? configuration : nil)
    }

    private func makeSession(_ host: LocalWorkspaceHost) -> WorkspaceSession {
        WorkspaceSession(rootURL: host.rootURL, host: host) { _, _ in
            preconditionFailure("このテストは文書を開かない")
        }
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    private static func snapshot(_ session: WorkspaceSession) -> RepositorySnapshot? {
        if case .loaded(let snapshot) = session.repository.state { snapshot } else { nil }
    }

    // MARK: - git のパスの設定（T52。仕様 SET-05）

    /// 設定の git のパスは開くたびに読む。存在しないパスでは理由つきで使えず、設定を戻して開き直すと開ける
    @Test(.timeLimit(.minutes(1)))
    func gitOverrideIsReadOnEachOpen() async throws {
        let repository = try makeRepository("repo")
        let override = Mutex<URL?>(URL(filePath: base + "/missing/git"))
        let host = try makeHost(repository, gitOverride: { override.withLock { $0 } })
        let session = makeSession(host)
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually {
            if case .unavailable = session.repository.state { true } else { false }
        })
        guard case .unavailable(let error) = session.repository.state else { return }
        guard case GitError.gitNotFound(let url) = error else {
            Issue.record("git が見つからない理由でない: \(error)")
            return
        }
        #expect(url?.path(percentEncoded: false) == base + "/missing/git")

        override.withLock { $0 = nil }
        session.repository.reopen()
        #expect(try await eventually { Self.snapshot(session) != nil })
        await close(session)
    }

    // MARK: - 制限モード（仕様 WS-07、NFR-11）

    /// リポジトリの設定の `core.fsmonitor` に、実行されると印を書くスクリプトを置く。
    /// 制限モードでは、ファイルと `.git` の変化を起こしても印が書かれない。信頼済みにすると書かれる
    @Test(.timeLimit(.minutes(1)))
    func restrictedModeDoesNotRunGit() async throws {
        let repository = try makeRepository("repo")
        let marker = base + "/fsmonitor-ran"
        let script = base + "/fsmonitor.sh"
        dir.write("fsmonitor.sh", "#!/bin/sh\n/usr/bin/touch '\(marker)'\nexit 1\n")
        chmod(script, 0o755)
        try git(["config", "core.fsmonitor", script], in: repository)
        // 印の前提: git の状態の読み取りがスクリプトを実行する
        try git(["status", "--porcelain"], in: repository)
        #expect(FileManager.default.fileExists(atPath: marker))
        try FileManager.default.removeItem(atPath: marker)

        let session = makeSession(try makeHost(repository))
        session.start()
        #expect(try await eventually { session.watchStatus == .watching })

        for decision in [TrustDecision?.none, .restricted] {
            if let decision {
                try await session.decideTrust(decision)
            }
            dir.write("repo/a.txt", "changed \(String(describing: decision))\n")
            dir.write("repo/.git/description", "changed \(String(describing: decision))\n")
            try FileManager.default.copyItem(
                atPath: repository + "/.git/refs/heads/main",
                toPath: repository + "/.git/refs/heads/copy-\(decision?.rawValue ?? "undetermined")"
            )
            // 監視の遅れ（0.1 秒）と、まとめ（最大 0.5 秒）を待つ
            try await Task.sleep(for: .seconds(1.5))
            #expect(!FileManager.default.fileExists(atPath: marker))
        }
        if case .restricted = session.repository.state {} else {
            Issue.record("制限モードでない: \(session.repository.state)")
        }

        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        #expect(FileManager.default.fileExists(atPath: marker))
        await close(session)
    }

    // MARK: - 開く

    /// 信頼済みにすると開いて読み、作業ツリーの変化で読み直す
    @Test(.timeLimit(.minutes(1)))
    func trustedSessionLoadsAndReloads() async throws {
        let repository = try makeRepository("repo")
        let session = makeSession(try makeHost(repository))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        let snapshot = try #require(Self.snapshot(session))
        #expect(snapshot.location.workTree.path(percentEncoded: false) == repository + "/")
        #expect(snapshot.mapping.workspacePrefix == [])
        #expect(snapshot.status.branch.head == .branch("main"))
        #expect(snapshot.status.entries.allSatisfy { if case .ignored = $0 { true } else { false } })

        dir.write("repo/new.txt", "new\n")
        #expect(try await eventually {
            Self.snapshot(session)?.status.entries.contains { $0.path == RepoPath("new.txt") } == true
        })
        await close(session)
    }

    /// サブフォルダを開くと、作業ツリーの根からの要素を持ち、ルートの外の `.git` の変化（ステージ）で読み直す
    @Test(.timeLimit(.minutes(1)))
    func subfolderWorkspaceWatchesOuterGitDirectory() async throws {
        let repository = try makeRepository("repo")
        dir.makeDirectory("repo/sub")
        dir.write("repo/sub/a.txt", "a\n")
        let session = makeSession(try makeHost(repository + "/sub"))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        #expect(Self.snapshot(session)?.mapping.workspacePrefix == ["sub"])
        #expect(Self.snapshot(session)?.status.entries.contains { $0.path == RepoPath("sub/a.txt") } == true)

        // ワークスペースの外で git を実行し、インデックスだけを変える
        try git(["add", "sub/a.txt"], in: repository)
        #expect(try await eventually {
            guard let entry = Self.snapshot(session)?.status.entries.first(where: { $0.path == RepoPath("sub/a.txt") }) else {
                return false
            }
            if case .tracked(let change) = entry { return change.staged == .added }
            return false
        })
        await close(session)
    }

    /// リポジトリでないフォルダで init すると、読み込み済みになる（T37。仕様 GIT-10、WS-06）
    @Test(.timeLimit(.minutes(1)))
    func initializeTurnsPlainFolderIntoRepository() async throws {
        dir.makeDirectory("plain")
        dir.write("plain/a.txt", "a\n")
        let session = makeSession(try makeHost(base + "/plain"))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually {
            if case .notRepository = session.repository.state { true } else { false }
        })

        try await session.repository.initializeRepository()

        #expect(try await eventually { Self.snapshot(session) != nil })
        #expect(Self.snapshot(session)?.location.workTree.path(percentEncoded: false) == base + "/plain/")
        #expect(Self.snapshot(session)?.status.entries.contains { $0 == .untracked(RepoPath("a.txt")) } == true)
        await close(session)
    }

    /// リポジトリでないフォルダは `.notRepository`
    @Test(.timeLimit(.minutes(1)))
    func plainFolderIsNotRepository() async throws {
        dir.makeDirectory("plain")
        let session = makeSession(try makeHost(base + "/plain"))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually {
            if case .notRepository = session.repository.state { true } else { false }
        })
        await close(session)
    }

    /// git の設定がないホストは、git が見つからないとして `.unavailable`
    @Test(.timeLimit(.minutes(1)))
    func hostWithoutGitIsUnavailable() async throws {
        let repository = try makeRepository("repo")
        let session = makeSession(try makeHost(repository, git: false))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually {
            if case .unavailable = session.repository.state { true } else { false }
        })
        guard case .unavailable(let error) = session.repository.state else { return }
        #expect(error as? GitError == .gitNotFound(nil))
        await close(session)
    }

    // MARK: - ワークツリーの監視（設計 3.4）

    /// ワークツリーの実体の git ディレクトリでの変化（コミット）が `.repository` として届き、状態を読み直す
    @Test(.timeLimit(.minutes(1)))
    func linkedWorktreeCommitArrivesAsRepositoryChange() async throws {
        let repository = try makeRepository("repo")
        try git(["worktree", "add", "-q", "-b", "feature", base + "/wt"], in: repository)
        let worktree = base + "/wt"
        let host = try makeHost(worktree)
        #expect(LocalWorkspaceHost.externalGitDirectories(forRoot: host.rootPath) == [repository + "/.git"])

        let collector = Collector(try await host.watchChanges(excluding: FileEventClassifier.hostExclusions))
        defer { collector.stop() }
        let session = makeSession(host)
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        let before = try #require(Self.snapshot(session)?.status.branch.commit)
        #expect(Self.snapshot(session)?.status.branch.head == .branch("feature"))

        // 作業ツリーのファイルは書かず、git ディレクトリだけを変える（空のコミット）
        try git(["commit", "-q", "--allow-empty", "-m", "second"], in: worktree)
        #expect(try await eventually {
            collector.elements.joined().contains { event in
                event.path.components.count > 1 && FileEventClassifier.route(event).repository
            }
        })
        #expect(try await eventually { Self.snapshot(session)?.status.branch.commit != before })
        await close(session)
    }

    // MARK: - git ディレクトリの探索（設計 3.4）

    @Test func gitDirectoryInsideRootIsNotExternal() throws {
        let repository = try makeRepository("repo")
        #expect(LocalWorkspaceHost.externalGitDirectories(forRoot: repository) == [])
        #expect(LocalWorkspaceHost.gitDirectories(forRoot: repository)?.gitDirectory == repository + "/.git")
    }

    @Test func subfolderFindsParentGitDirectory() throws {
        let repository = try makeRepository("repo")
        dir.makeDirectory("repo/sub")
        dir.makeDirectory("repo/sub/deeper")
        #expect(LocalWorkspaceHost.externalGitDirectories(forRoot: repository + "/sub/deeper") == [repository + "/.git"])
    }

    @Test func linkedWorktreeUsesCommonDirectory() throws {
        let repository = try makeRepository("repo")
        try git(["worktree", "add", "-q", "-b", "feature", base + "/wt"], in: repository)
        let directories = try #require(LocalWorkspaceHost.gitDirectories(forRoot: base + "/wt"))
        #expect(directories.gitDirectory == repository + "/.git/worktrees/wt")
        #expect(directories.commonDirectory == repository + "/.git")
    }

    /// サブモジュールのように、`.git` ファイルが共通の git ディレクトリを持たない git ディレクトリを指すとき
    @Test func gitFileWithoutCommonDirectory() throws {
        dir.makeDirectory("separate")
        dir.makeDirectory("work")
        try git(["init", "-q", "--separate-git-dir", base + "/separate/git", base + "/work"], in: base)
        #expect(LocalWorkspaceHost.externalGitDirectories(forRoot: base + "/work") == [base + "/separate/git"])
    }

    @Test func folderOutsideRepositoryHasNoGitDirectory() {
        dir.makeDirectory("plain")
        #expect(LocalWorkspaceHost.gitDirectories(forRoot: base + "/plain") == nil)
    }
}
