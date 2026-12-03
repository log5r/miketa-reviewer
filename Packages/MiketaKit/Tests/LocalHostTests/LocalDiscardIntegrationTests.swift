import DiffCore
import Foundation
import GitCLI
import GitKit
@testable import LocalHost
import ProcessKit
import Testing
import WorkspaceKit

/// 破棄（T36。設計 2.5、5.3 の手順 6、5.4。仕様 GIT-03、DF-15、NFR-06、NFR-07）。
///
/// 実際のホスト（テスト用のゴミ箱）と git で、記録してから破棄することを確かめる。
@MainActor
struct LocalDiscardIntegrationTests {
    private static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    private static let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    private let dir: TemporaryDirectory
    /// 実体のパス（`/private/var/…`）
    private let base: String
    private var repository: String { base + "/repo" }
    private var trash: String { base + "/trash" }

    init() throws {
        dir = try TemporaryDirectory()
        base = try WorkspaceID.normalizedPath(of: dir.url)
        dir.makeDirectory("home")
        dir.makeDirectory("trash")
        dir.makeDirectory("repo")
    }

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

    @discardableResult
    private func git(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = URL(filePath: repository, directoryHint: .isDirectory)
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

    private func write(_ relative: String, _ bytes: [UInt8]) throws {
        try Data(bytes).write(to: URL(filePath: repository + "/" + relative))
    }

    private func read(_ relative: String) -> [UInt8]? {
        (try? Data(contentsOf: URL(filePath: repository + "/" + relative))).map(Array.init)
    }

    /// 信頼済みで読み込み済みのセッション
    private func loadedSession() async throws -> WorkspaceSession {
        var executor = GitRepositoryExecutor.Configuration()
        executor.environmentOverrides = Self.isolation
        let configuration = LocalGitConfiguration(
            shellEnvironment: ShellEnvironment(fixed: ProcessEnvironment(environment)),
            executor: executor
        )
        let host = try LocalWorkspaceHost(
            folder: URL(filePath: repository, directoryHint: .isDirectory),
            trashDirectory: URL(filePath: trash, directoryHint: .isDirectory),
            git: configuration
        )
        let session = WorkspaceSession(rootURL: host.rootURL, host: host) { _, _ in
            preconditionFailure("このテストは文書を開かない")
        }
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually {
            if case .loaded = session.repository.state { true } else { false }
        })
        return session
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    private func diff(index: [UInt8], workTree: [UInt8]) async throws -> FileDiff {
        let old = DiffText(bytes: index)
        let new = DiffText(bytes: workTree)
        return FileDiff(old: old, new: new, lines: try await LineDiffer.diff(from: old, to: new))
    }

    // Shift_JIS の「あ」と「い」
    private static let a: [UInt8] = [0x82, 0xA0]
    private static let i: [UInt8] = [0x82, 0xA2]

    /// 変更、削除、作業ツリーでの名前変更（削除と未追跡）、選択した行を、記録してから破棄する
    @Test(.timeLimit(.minutes(1)))
    func discardsAfterRecording() async throws {
        try git(["init", "-q", "-b", "main"])
        dir.write("repo/.gitattributes", "*.txt -text\n")
        dir.write("repo/modified.txt", "original\n")
        dir.write("repo/deleted.txt", "deleted\n")
        dir.write("repo/old-name.txt", "moved\n")
        // CRLF、Shift_JIS、末尾の改行なし
        let indexBytes = Self.a + Array("\r\nb\r\nc".utf8)
        try write("sjis.txt", indexBytes)
        try git(["add", "."])
        try git(["commit", "-q", "-m", "base"])

        dir.write("repo/modified.txt", "changed\n")
        try FileManager.default.removeItem(atPath: repository + "/deleted.txt")
        try FileManager.default.moveItem(atPath: repository + "/old-name.txt", toPath: repository + "/new-name.txt")
        let workTreeBytes = Self.i + Array("\r\nb\r\nc2".utf8)
        try write("sjis.txt", workTreeBytes)
        let session = try await loadedSession()
        let lineDiff = try await diff(index: indexBytes, workTree: workTreeBytes)
        #expect(lineDiff.lines.changes.count == 2)

        let snapshot = try #require(try await session.repository.discard([
            .trackedFile(RepoPath("modified.txt")),
            .trackedFile(RepoPath("deleted.txt")),
            .trackedFile(RepoPath("old-name.txt")),
            .untrackedFile(RepoPath("new-name.txt")),
            .lines(path: RepoPath("sjis.txt"), diff: lineDiff, selection: IndexEdit.Selection(changes: lineDiff.lines.changes.suffix(1))),
        ]))

        // 作業ツリー
        #expect(dir.contents("repo/modified.txt") == "original\n")
        #expect(dir.contents("repo/deleted.txt") == "deleted\n")
        #expect(dir.contents("repo/old-name.txt") == "moved\n")
        #expect(!dir.exists("repo/new-name.txt"))
        #expect(dir.contents("trash/new-name.txt") == "moved\n")
        // 選んだ行だけが戻り、触れていない行のバイト列（Shift_JIS、CRLF）は変わらない
        #expect(read("sjis.txt") == Self.i + Array("\r\nb\r\nc".utf8))
        // スナップショットは破棄の前の作業ツリーを持つ
        #expect(try git(["show", "\(snapshot.refName):modified.txt"]) == "changed\n")
        #expect(try git(["show", "\(snapshot.refName):new-name.txt"]) == "moved\n")
        #expect(try git(["ls-tree", "--name-only", snapshot.refName]).contains("deleted.txt") == false)
        // Shift_JIS は UTF-8 の文字列にできないので、oid で比べる
        try Data(workTreeBytes).write(to: URL(filePath: base + "/expected.bin"))
        #expect(try git(["rev-parse", "\(snapshot.refName):sjis.txt"]) == (try git(["hash-object", "--no-filters", base + "/expected.bin"])))
        await close(session)
    }

    /// 記録に失敗したら、何も破棄しない
    @Test(.timeLimit(.minutes(1)))
    func failedRecordDiscardsNothing() async throws {
        try git(["init", "-q", "-b", "main"])
        dir.write("repo/a.txt", "a\n")
        try git(["add", "."])
        try git(["commit", "-q", "-m", "base"])
        dir.write("repo/a.txt", "changed\n")
        dir.write("repo/untracked.txt", "u\n")
        // 一時インデックスのディレクトリを作れなくする
        dir.write("repo/.git/miketa", "")
        let session = try await loadedSession()

        await #expect(throws: (any Error).self) {
            try await session.repository.discard([.trackedFile(RepoPath("a.txt")), .untrackedFile(RepoPath("untracked.txt"))])
        }

        #expect(dir.contents("repo/a.txt") == "changed\n")
        #expect(dir.contents("repo/untracked.txt") == "u\n")
        #expect(dir.storedNames(in: "trash").isEmpty)
        await close(session)
    }
}
