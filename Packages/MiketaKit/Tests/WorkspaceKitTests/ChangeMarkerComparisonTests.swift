import DiffCore
import Foundation
import GitKit
import Testing
import WorkspaceKit

/// ガターの変更マーカーの相手と比較、「元に戻す」の編集（T50。設計 8.1。仕様 ED-07、計画 2 の K9）
struct ChangeMarkerComparisonTests {
    private static let commit = ObjectID(hex: String(repeating: "1", count: 40))!
    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!

    private static func snapshot(entries: [StatusEntry], commit: ObjectID? = commit, prefix: [String] = []) -> RepositorySnapshot {
        let workTree = URL(filePath: "/repo", directoryHint: .isDirectory)
        return RepositorySnapshot(
            location: RepositoryLocation(
                workTree: workTree,
                gitDirectory: workTree.appending(path: ".git", directoryHint: .isDirectory),
                commonGitDirectory: workTree.appending(path: ".git", directoryHint: .isDirectory)
            ),
            mapping: RepositoryPathMapping(workspacePrefix: prefix),
            status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: commit), entries: entries)
        )
    }

    private static func tracked(_ path: String, originalPath: String? = nil, staged: ChangeKind?, unstaged: ChangeKind?) -> StatusEntry {
        .tracked(TrackedChange(
            path: RepoPath(path), originalPath: originalPath.map(RepoPath.init), similarity: originalPath == nil ? nil : 100,
            staged: staged, unstaged: unstaged,
            headMode: .regular, indexMode: .regular, worktreeMode: .regular, headID: zero, indexID: zero
        ))
    }

    private static func base(_ path: String, _ snapshot: RepositorySnapshot) -> ChangeMarkerBase? {
        ChangeMarkerBase.make(for: WorkspacePath(path)!, snapshot: snapshot)
    }

    // MARK: - 相手

    /// 変更のない追跡中のファイルと変更したファイルは、HEAD のコミットの同じパス
    @Test func trackedFilesCompareWithHead() {
        let snapshot = Self.snapshot(entries: [Self.tracked("b.txt", staged: nil, unstaged: .modified)])
        #expect(Self.base("a.txt", snapshot) == ChangeMarkerBase(commit: Self.commit, path: RepoPath("a.txt")))
        #expect(Self.base("b.txt", snapshot) == ChangeMarkerBase(commit: Self.commit, path: RepoPath("b.txt")))
        // 最初のコミットの前は、コミットがない（相手は空）
        let unborn = Self.snapshot(entries: [Self.tracked("a.txt", staged: .added, unstaged: nil)], commit: nil)
        #expect(Self.base("a.txt", unborn) == ChangeMarkerBase(commit: nil, path: RepoPath("a.txt")))
    }

    /// 未追跡と無視したファイル、無視・未追跡のディレクトリの配下には印を出さない（K9）
    @Test func untrackedAndIgnoredFilesHaveNoBase() {
        let snapshot = Self.snapshot(entries: [
            .untracked(RepoPath("new.txt")),
            .ignored(RepoPath("debug.log")),
            .ignored(RepoPath("build/")),
            .untracked(RepoPath("vendor/")),
        ])
        #expect(Self.base("new.txt", snapshot) == nil)
        #expect(Self.base("debug.log", snapshot) == nil)
        #expect(Self.base("build/out/a.txt", snapshot) == nil)
        #expect(Self.base("vendor/lib.c", snapshot) == nil)
        // 名前が前方一致するだけのファイルは対象
        #expect(Self.base("buildfile", snapshot) != nil)
        #expect(Self.base("new.txt.orig", snapshot) != nil)
    }

    /// ステージした名前変更は、HEAD の元のパスと比べる。サブフォルダを開いたときはリポジトリのパスに直す
    @Test func renamesAndSubfolders() {
        let renamed = Self.snapshot(entries: [Self.tracked("new.swift", originalPath: "old.swift", staged: .renamed, unstaged: nil)])
        #expect(Self.base("new.swift", renamed)?.path == RepoPath("old.swift"))
        let subfolder = Self.snapshot(entries: [.untracked(RepoPath("sub/b.txt"))], prefix: ["sub"])
        #expect(Self.base("a.txt", subfolder)?.path == RepoPath("sub/a.txt"))
        #expect(Self.base("b.txt", subfolder) == nil)
    }

    // MARK: - 復号と比較

    /// 内容がないときは空、バイナリは印を出さない
    @Test func decodingBase() async throws {
        let empty = try #require(try await ChangeMarkerBaseText.decode(nil))
        #expect(empty.text.isEmpty)
        #expect(try await ChangeMarkerBaseText.decode(Data([0x41, 0x00, 0x42, 0x0A, 0x00, 0x00])) == nil)
        let text = try #require(try await ChangeMarkerBaseText.decode(Data("a\r\nb\n".utf8)))
        #expect(text.text == "a\r\nb\n")
        #expect(text.diffText.lineCount == 2)
    }

    /// 閾値を超えるバッファでは印を出さない（ED-15 の暫定値）
    @Test func limits() {
        #expect(!ChangeMarkerComparison.exceedsLimits(utf16Length: 1_000, lineCount: 100_000))
        #expect(ChangeMarkerComparison.exceedsLimits(utf16Length: 1_000, lineCount: 100_001))
        #expect(ChangeMarkerComparison.exceedsLimits(utf16Length: DiffTabComputer.maximumByteCount + 1, lineCount: 10))
    }

    private func compare(_ base: String, _ current: String) async throws -> ChangeMarkerComparison {
        try await ChangeMarkerComparison.compare(base: ChangeMarkerBaseText(base), current: current)
    }

    /// 変更 `index` を元に戻した本文
    private func reverting(_ index: Int, base: String, current: String) async throws -> String {
        let comparison = try await compare(base, current)
        let edit = comparison.revertEdit(forChange: index, lineIndex: LineIndex(current))
        return (current as NSString).replacingCharacters(in: NSRange(edit.range), with: edit.replacement)
    }

    /// 変更ごとの印と、元に戻したときに HEAD の行に戻ること
    @Test func revertingEachKind() async throws {
        let base = "one\ntwo\nthree\nfour\nfive\n"
        let current = "zero\none\nTWO\nthree\nfive\n"
        let comparison = try await compare(base, current)
        #expect(comparison.markers.map(\.kind) == [.added, .modified, .deleted])
        #expect(try await reverting(0, base: base, current: current) == "one\nTWO\nthree\nfive\n")
        #expect(try await reverting(1, base: base, current: current) == "zero\none\ntwo\nthree\nfive\n")
        #expect(try await reverting(2, base: base, current: current) == "zero\none\nTWO\nthree\nfour\nfive\n")
    }

    /// 先頭と末尾の削除を元に戻す
    @Test func revertingDeletionsAtStartAndEnd() async throws {
        let base = "a\nb\nc\nd\n"
        let current = "b\nc\n"
        let comparison = try await compare(base, current)
        #expect(comparison.markers == [
            ChangeMarker(kind: .deleted, lines: 0..<0, change: 0),
            ChangeMarker(kind: .deleted, lines: 2..<2, change: 1),
        ])
        #expect(try await reverting(0, base: base, current: current) == "a\nb\nc\n")
        #expect(try await reverting(1, base: base, current: current) == "b\nc\nd\n")
        // 全部を消した文書
        #expect(try await reverting(0, base: base, current: "") == base)
    }

    /// 末尾の改行の有無と改行コードは、HEAD の行のまま戻す（正規化しない。ED-05）
    @Test func revertingKeepsLineBreaksOfHead() async throws {
        // 末尾に改行を足した → 最後の行の変更。元に戻すと改行がなくなる
        #expect(try await reverting(0, base: "a\nb", current: "a\nb\n") == "a\nb")
        // 末尾の改行を消した
        #expect(try await reverting(0, base: "a\nb\n", current: "a\nb") == "a\nb\n")
        // CRLF の行を LF で書き換えた → CRLF に戻る
        #expect(try await reverting(0, base: "a\r\nb\r\nc\r\n", current: "a\r\nB\nc\r\n") == "a\r\nb\r\nc\r\n")
        // 全角の文字（UTF-16 と UTF-8 で長さが違う）の後ろの行
        #expect(try await reverting(0, base: "日本語\n二行目\n三行目\n", current: "日本語\n2\n三行目\n") == "日本語\n二行目\n三行目\n")
    }
}

/// `RepositoryModel` の相手の口（T50。仕様 WS-07、NFR-11）
@MainActor
struct ChangeMarkerBaseProviderTests {
    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
    private let contents = FakeFileContents()
    private let host: FakeWorkspaceHost
    private let clock = ManualClock()

    init() {
        host = FakeWorkspaceHost(fileContents: contents)
    }

    private func startSession() async -> WorkspaceSession {
        host.git.setOutcome(.repository(FakeGit.location(workTree: "/private/tmp/Example")))
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        return session
    }

    private static func isLoaded(_ state: RepositoryState) -> Bool {
        if case .loaded = state { true } else { false }
    }

    /// 制限モードと未確認では相手がなく、git を呼ばない
    @Test(arguments: [TrustDecision?.none, .restricted])
    func noBaseWithoutTrust(decision: TrustDecision?) async throws {
        let session = await startSession()
        if let decision {
            try await session.decideTrust(decision)
        }
        await settle()
        #expect(session.repository.changeMarkerBase(for: WorkspacePath("a.txt")!) == nil)
        #expect(host.git.openCount == 0)
        #expect(host.git.client.otherCallCount == 0)
        session.close()
        await session.waitUntilClosed()
    }

    /// 信頼済みで読み込み済みなら、決めたコミットの内容を作業ツリーの形で読む。コミットがなければ git を呼ばない
    @Test func readsBaseAtCommitInWorkingTreeForm() async throws {
        let commit = ObjectID(hex: String(repeating: "a", count: 40))!
        host.git.client.setStatus(RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: commit), entries: []))
        host.git.client.setBlob(.revision(commit.hex), "a.txt", "head\n")
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isLoaded(session.repository.state) }

        let base = try #require(session.repository.changeMarkerBase(for: WorkspacePath("a.txt")!))
        #expect(base == ChangeMarkerBase(commit: commit, path: RepoPath("a.txt")))
        let data = try await session.repository.readChangeMarkerBase(base)
        #expect(data == Data("head\n".utf8))
        #expect(host.git.client.blobReads == [FakeBlobRead(source: .revision(commit.hex), path: "a.txt", form: .workingTree)])

        #expect(try await session.repository.readChangeMarkerBase(ChangeMarkerBase(commit: nil, path: RepoPath("a.txt"))) == nil)
        #expect(host.git.client.blobReads.count == 1)
        session.close()
        await session.waitUntilClosed()
    }
}

private func settle() async {
    for _ in 0..<20 {
        await Task.yield()
    }
    try? await Task.sleep(for: .milliseconds(20))
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
