import AgentKit
import DiffCore
import Foundation
import GitCLI
import GitKit
@testable import LocalHost
import ProcessKit
import Testing
@testable import WorkspaceKit

/// ターンの差分の内容の取得（T70。設計 2.5 の「ターンの差分のタブ」。AG-13、DF-19、M12）。本物の git で確かめる
@MainActor
struct TurnChangeIntegrationTests {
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

    private static let longText = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"

    /// タブの指す先。ワークスペースの中はワークスペースのパス、外（サブフォルダを開いた）はリポジトリのパス
    @Test(.timeLimit(.minutes(1)))
    func locationsFollowTheWorkspaceRoot() async throws {
        let repository = try makeRepository("repo")
        dir.makeDirectory("repo/sub")
        dir.write("repo/sub/a.txt", "one\n")
        try git(["add", "."], in: repository)
        try git(["commit", "-q", "-m", "sub"], in: repository)
        let session = makeSession(try makeHost(repository + "/sub"))
        let ref = TurnSummaryRecord.SnapshotReference(refName: "refs/miketa/x", commit: String(repeating: "a", count: 40))
        func target(_ path: String) -> TurnChangeTarget {
            let file = TurnSummaryRecord.ChangedFile(kind: .modified, path: path)
            return TurnChangeTarget(scope: .session, start: ref, end: ref, files: [file], file: file)
        }
        // 読み終えるまでは分からない
        #expect(session.turnChangeLocation(for: target("sub/a.txt")) == nil)
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        #expect(session.turnChangeLocation(for: target("sub/a.txt")) == .workspace(WorkspacePath("a.txt")!))
        #expect(session.turnChangeLocation(for: target("README.md")) == .outsideWorkspace(RepoPath("README.md")))
        await close(session)
    }

    @Test(.timeLimit(.minutes(1)))
    func contentsOfEachKindOfChangeAreRead() async throws {
        let repository = try makeRepository("repo")
        dir.write("repo/a.txt", "one\ntwo\n")
        dir.write("repo/old.txt", Self.longText)
        try git(["add", "."], in: repository)
        try git(["commit", "-q", "-m", "files"], in: repository)
        let session = makeSession(try makeHost(repository))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        let store = try #require(session.repository.snapshotStore)

        let start = try await store.record(.turnStart, scope: .session("s1"))
        dir.write("repo/a.txt", "one\nTWO\n")
        dir.write("repo/new.txt", "fresh\n")
        try FileManager.default.removeItem(atPath: repository + "/README.md")
        try FileManager.default.moveItem(atPath: repository + "/old.txt", toPath: repository + "/renamed.txt")
        let end = try await store.record(.turnEnd, scope: .session("s1"))
        let startRef = TurnSummaryRecord.SnapshotReference(refName: start.refName, commit: start.commit.hex)
        let endRef = TurnSummaryRecord.SnapshotReference(refName: end.refName, commit: end.commit.hex)

        let files = try await session.turnChanges(from: startRef, to: endRef)
        #expect(Set(files) == [
            TurnSummaryRecord.ChangedFile(kind: .modified, path: "a.txt"),
            TurnSummaryRecord.ChangedFile(kind: .added, path: "new.txt"),
            TurnSummaryRecord.ChangedFile(kind: .deleted, path: "README.md"),
            TurnSummaryRecord.ChangedFile(kind: .renamed, path: "renamed.txt", oldPath: "old.txt"),
        ])

        func content(_ file: TurnSummaryRecord.ChangedFile) async throws -> (TurnChangeComputer.Input, DiffTabContent) {
            let target = TurnChangeTarget(scope: .turn("turn-1"), start: startRef, end: endRef, files: files, file: file)
            let input = try await session.readTurnChange(target)
            return (input, try await TurnChangeComputer.compute(input))
        }
        let modified = try await content(TurnSummaryRecord.ChangedFile(kind: .modified, path: "a.txt"))
        guard case .text(let diff) = modified.1.body else { Issue.record("\(modified.1.body)"); return }
        #expect(diff.oldLines == ["one", "two"])
        #expect(diff.newLines == ["one", "TWO"])
        #expect(modified.1.editBasis == nil)

        let added = try await content(TurnSummaryRecord.ChangedFile(kind: .added, path: "new.txt"))
        #expect(added.0.old == nil)
        #expect(added.0.new == Data("fresh\n".utf8))

        let deleted = try await content(TurnSummaryRecord.ChangedFile(kind: .deleted, path: "README.md"))
        #expect(deleted.0.old == Data("hello\n".utf8))
        #expect(deleted.0.new == nil)

        let renamed = try await content(TurnSummaryRecord.ChangedFile(kind: .renamed, path: "renamed.txt", oldPath: "old.txt"))
        #expect(renamed.0.similarity != nil)
        #expect(renamed.1.notes.first == .renamed(from: RepoPath("old.txt"), similarity: renamed.0.similarity))
        guard case .identical = renamed.1.body else { Issue.record("\(renamed.1.body)"); return }

        // 参照の確認（M12）。消した参照は外す
        #expect(await session.existingSnapshots([start.refName, end.refName, "refs/miketa/x/s1/000099-turn-end"])
            == [start.refName, end.refName])
        try git(["update-ref", "-d", start.refName], in: repository)
        #expect(await session.existingSnapshots([start.refName, end.refName]) == [end.refName])

        // タブで開くと、選んだときに読む
        let documents = session.documents
        let target = TurnChangeTarget(scope: .turn("turn-1"), start: startRef, end: endRef, files: files,
                                      file: TurnSummaryRecord.ChangedFile(kind: .modified, path: "a.txt"))
        let tab = documents.openTurnChange(target, location: .workspace(WorkspacePath("a.txt")!), presentation: .preview)
        #expect(try await eventually { tab.diff?.loadedContent != nil })
        await close(session)
    }

    /// モードだけの変化とサブモジュール（入れ子のリポジトリ）の変化は、ツリーの項目から読む
    @Test(.timeLimit(.minutes(1)))
    func modeAndSubmoduleChangesAreRead() async throws {
        let repository = try makeRepository("repo")
        dir.write("repo/run.sh", "echo hi\n")
        // 追跡しているサブモジュール（入れ子のリポジトリを gitlink として記録する）
        let nested = try makeRepository("repo/sub")
        let nestedBefore = try git(["rev-parse", "HEAD"], in: nested).trimmingCharacters(in: .whitespacesAndNewlines)
        try git(["add", "run.sh", "sub"], in: repository)
        try git(["commit", "-q", "-m", "script and submodule"], in: repository)
        let session = makeSession(try makeHost(repository))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        let store = try #require(session.repository.snapshotStore)

        let start = try await store.record(.turnStart, scope: .session("s1"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repository + "/run.sh")
        try git(["commit", "-q", "--allow-empty", "-m", "moved"], in: nested)
        let nestedAfter = try git(["rev-parse", "HEAD"], in: nested).trimmingCharacters(in: .whitespacesAndNewlines)
        let end = try await store.record(.turnEnd, scope: .session("s1"))
        let startRef = TurnSummaryRecord.SnapshotReference(refName: start.refName, commit: start.commit.hex)
        let endRef = TurnSummaryRecord.SnapshotReference(refName: end.refName, commit: end.commit.hex)
        let files = try await session.turnChanges(from: startRef, to: endRef)

        func content(_ path: String) async throws -> (TurnChangeComputer.Input, DiffTabContent) {
            let file = try #require(files.first { $0.path == path }, "\(files)")
            let target = TurnChangeTarget(scope: .turn("turn-1"), start: startRef, end: endRef, files: files, file: file)
            let input = try await session.readTurnChange(target)
            return (input, try await TurnChangeComputer.compute(input))
        }
        let script = try await content("run.sh")
        guard case .identical = script.1.body else { Issue.record("\(script.1.body)"); return }
        #expect(script.1.notes == [.modeChanged(old: .regular, new: .executable)])

        let submodule = try await content("sub")
        #expect(submodule.0.oldMode == .submodule)
        #expect(submodule.0.newMode == .submodule)
        guard case .submodule(let old?, let new?, false) = submodule.1.body else { Issue.record("\(submodule.1.body)"); return }
        #expect(old.hex == nestedBefore)
        #expect(new.hex == nestedAfter)
        await close(session)
    }

    /// ターンの差分の採否（T73。RV-03、DF-15、NFR-06、NFR-07）。採用したハンクだけがステージされ、差し戻したハンクだけが
    /// 作業ツリーから消え、その前に `pre-discard` が記録される。ターンの後にインデックスが変わると読み替えない
    @Test(.timeLimit(.minutes(1)))
    func acceptingAndRevertingHunksInTheTurnDiff() async throws {
        let repository = try makeRepository("repo")
        dir.write("repo/a.txt", Self.longText)
        try git(["add", "a.txt"], in: repository)
        try git(["commit", "-q", "-m", "a"], in: repository)
        let session = makeSession(try makeHost(repository))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(try await eventually { Self.snapshot(session) != nil })
        let store = try #require(session.repository.snapshotStore)

        let start = try await store.record(.turnStart, scope: .session("s1"))
        var lines = (1...30).map { "line \($0)" }
        lines[2] = "LINE 3"
        lines[24] = "LINE 25"
        dir.write("repo/a.txt", lines.joined(separator: "\n") + "\n")
        let end = try await store.record(.turnEnd, scope: .session("s1"))
        session.repository.refresh()
        #expect(try await eventually { Self.snapshot(session)?.status.entries.contains { $0.path == RepoPath("a.txt") } == true })

        let startRef = TurnSummaryRecord.SnapshotReference(refName: start.refName, commit: start.commit.hex)
        let endRef = TurnSummaryRecord.SnapshotReference(refName: end.refName, commit: end.commit.hex)
        let file = TurnSummaryRecord.ChangedFile(kind: .modified, path: "a.txt")
        let target = TurnChangeTarget(scope: .turn("turn-1"), start: startRef, end: endRef, files: [file], file: file)
        let tab = session.documents.openTurnChange(target, location: .workspace(WorkspacePath("a.txt")!), presentation: .pinned)

        /// 読み替えた前提がそろうまで待つ
        func loaded() async throws -> (FileDiff, DiffEditBasis) {
            #expect(try await eventually { tab.diff?.loadedContent?.editBasis != nil })
            let content = try #require(tab.diff?.loadedContent)
            guard case .text(let text) = content.body, let basis = content.editBasis else {
                throw IntegrationError.unexpected("\(content.body)")
            }
            return (text.diff, basis)
        }

        // 採用: 最初のハンクだけをステージする
        let (diff, basis) = try await loaded()
        #expect(basis.comparison == .workingTreeToIndex)
        let changes = diff.lines.changes
        #expect(changes.count == 2)
        try await session.repository.apply(.stage, to: diff, basis: basis, selection: IndexEdit.Selection(changes: [changes[0]]))
        let staged = try git(["diff", "--cached"], in: repository)
        #expect(staged.contains("+LINE 3"))
        #expect(!staged.contains("LINE 25"))
        // インデックスが開始時と変わったので、計算し直したタブでは読み替えない
        #expect(try await eventually { tab.diff?.loadedContent?.notes.contains(.reviewUnavailable) == true })
        #expect(tab.diff?.loadedContent?.editBasis == nil)

        // ステージを戻すと、また読み替える。差し戻し: 2 つ目のハンクだけを作業ツリーから消す
        try git(["reset", "-q"], in: repository)
        session.repository.refresh()
        let (again, againBasis) = try await loaded()
        let second = again.lines.changes[1]
        let snapshot = try #require(
            try await session.repository.apply(.discard, to: again, basis: againBasis, selection: IndexEdit.Selection(changes: [second]))
        )
        #expect(snapshot.kind == .preDiscard)
        var expected = lines
        expected[24] = "line 25"
        let disk = try String(contentsOfFile: repository + "/a.txt", encoding: .utf8)
        #expect(disk == expected.joined(separator: "\n") + "\n")
        #expect(try git(["diff", "--cached"], in: repository).isEmpty)
        await close(session)
    }

    private enum IntegrationError: Error {
        case unexpected(String)
    }

    /// リポジトリを開けていなければ、参照を確かめられない（nil）
    @Test(.timeLimit(.minutes(1)))
    func snapshotsCannotBeCheckedWithoutARepository() async throws {
        dir.makeDirectory("plain")
        let session = makeSession(try makeHost(base + "/plain"))
        session.start()
        try await session.decideTrust(.trusted)
        #expect(await session.existingSnapshots(["refs/miketa/x/s1/000001-turn-start"]) == nil)
        await close(session)
    }
}
