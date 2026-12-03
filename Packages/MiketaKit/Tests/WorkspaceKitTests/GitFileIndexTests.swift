import Foundation
import GitKit
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }

/// 受け取った変化の数を数える部品。セッションが変化を渡し終えたことを確かめる
@MainActor
private final class ChangeCounter: WorkspaceChangeReceiving {
    private(set) var count = 0
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func workspaceDidChange(_ change: WorkspaceChange) {
        count += 1
        let ready = waiters.filter { $0.count <= count }
        waiters.removeAll { $0.count <= count }
        ready.forEach { $0.continuation.resume() }
    }

    func waitForChanges(_ count: Int) async {
        guard self.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

/// クイックオープンの索引の、git の一覧への切り替え（T41。設計 2.5。仕様 NAV-01、WS-07）
@MainActor
struct GitFileIndexTests {
    private func paths(_ index: FileNameIndex) -> Set<String> {
        Set(index.snapshot.allPaths.map(\.description))
    }

    // MARK: - 索引

    /// git の一覧に切り替えると、表を一覧で置き換える。作業ツリーの変化は受けない
    @Test func gitListingReplacesWalkedContents() async {
        let listing = IndexTestListing()
        listing.addFile("a.txt")
        listing.addFile("debug.log")
        listing.addFile("node_modules/lib/index.js")
        let index = FileNameIndex(listing: listing)
        index.build()
        await index.waitUntilSettled()
        #expect(paths(index) == ["a.txt", "debug.log"])

        index.listFromGit { [path("a.txt"), path("node_modules/lib/index.js"), path("src/new.swift")] }
        await index.waitUntilSettled()

        #expect(index.source == .git)
        #expect(index.state == .ready)
        // 範囲は git に任せる（追跡している node_modules の中も入る。無視したファイルは入らない）
        #expect(paths(index) == ["a.txt", "node_modules/lib/index.js", "src/new.swift"])
        #expect(index.fileCount == 3)

        listing.addFile("other.txt")
        index.workspaceDidChange(.workTree(WorkspaceChangeSet([item("other.txt")])))
        await index.waitUntilSettled()
        #expect(!paths(index).contains("other.txt"))
    }

    /// 読み直すたびに一覧を読み直す。読み直しの途中の要求は、終わった後に 1 回にまとめる
    @Test func relistsCoalesceWhileListing() async {
        let index = FileNameIndex(listing: IndexTestListing())
        var calls = 0
        var files = ["a.txt"]
        let list: GitFileListing = {
            calls += 1
            let result = files.map(path)
            await Task.yield()
            return result
        }
        index.listFromGit(list)
        index.listFromGit(list)
        index.listFromGit(list)
        await index.waitUntilSettled()
        #expect(calls == 2)
        #expect(paths(index) == ["a.txt"])

        files.append("b.txt")
        index.listFromGit(list)
        await index.waitUntilSettled()
        #expect(calls == 3)
        #expect(paths(index) == ["a.txt", "b.txt"])
    }

    /// 一覧に失敗したら前の中身のまま
    @Test func failedListingKeepsContents() async {
        let index = FileNameIndex(listing: IndexTestListing())
        index.listFromGit { [path("a.txt")] }
        await index.waitUntilSettled()

        index.listFromGit { throw RepositoryError.notAvailable }
        await index.waitUntilSettled()

        #expect(paths(index) == ["a.txt"])
        #expect(index.state == .ready)
    }

    /// 走査に戻すと、表を空にして walk で作り直す
    @Test func fileSystemListingRebuildsByWalking() async {
        let listing = IndexTestListing()
        listing.addFile("a.txt")
        listing.addFile("debug.log")
        let index = FileNameIndex(listing: listing)
        index.listFromGit { [path("a.txt"), path("gone.txt")] }
        await index.waitUntilSettled()

        index.listFromFileSystem()
        await index.waitUntilSettled()

        #expect(index.source == .fileSystem)
        #expect(paths(index) == ["a.txt", "debug.log"])
    }

    /// 止めた後は切り替えない
    @Test func stoppedIndexIgnoresGitListing() async {
        let index = FileNameIndex(listing: IndexTestListing())
        index.stop()
        index.listFromGit { [path("a.txt")] }
        await index.waitUntilSettled()
        #expect(index.source == .fileSystem)
        #expect(index.fileCount == 0)
    }

    // MARK: - セッション
    //
    // 偽のホストの walk は何も返さない。走査の索引には、項目の変化（`entry(at:)` で確かめる）で入れる

    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
    private let host = FakeWorkspaceHost(fileContents: FakeFileContents())
    private let clock = ManualClock()
    private let counter = ChangeCounter()

    private var client: FakeGitClient { host.git.client }

    private func startSession() async -> WorkspaceSession {
        host.git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.addChangeReceiver(counter)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        return session
    }

    private func emit(_ events: [FileSystemEvent]) async {
        let before = counter.count
        host.emit(events)
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        await counter.waitForChanges(before + 1)
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    /// 信頼済みにすると git の一覧になる。新しい未追跡ファイルが入り、無視したファイルは入らない
    @Test func trustedRepositoryUsesGitListing() async throws {
        host.addFile("a.txt")
        host.addFile("debug.log")
        client.setListedFiles(["a.txt"])
        let session = await startSession()
        await waitUntil { session.fileIndex.state == .ready }
        #expect(session.fileIndex.source == .fileSystem)

        try await session.decideTrust(.trusted)
        await waitUntil { session.fileIndex.source == .git && session.fileIndex.fileCount == 1 }
        #expect(paths(session.fileIndex) == ["a.txt"])

        host.addFile("new.txt")
        client.setListedFiles(["a.txt", "new.txt"])
        await emit([item("new.txt")])
        await waitUntil { session.fileIndex.fileCount == 2 }
        #expect(paths(session.fileIndex) == ["a.txt", "new.txt"])

        // 信頼を取り消すと走査に戻り、作り直す（git の一覧の中身を残さない）
        let listed = client.listCount
        try await session.revokeTrust()
        await waitUntil { session.fileIndex.source == .fileSystem && session.fileIndex.state == .ready }
        #expect(session.fileIndex.fileCount == 0)
        await emit([item("debug.log")])
        await waitUntil { session.fileIndex.fileCount == 1 }
        #expect(paths(session.fileIndex) == ["debug.log"])
        #expect(client.listCount == listed)
        await close(session)
    }

    /// サブフォルダを開いたときは、ワークスペースの中のパスだけにする
    @Test func gitListingIsLimitedToWorkspace() async throws {
        let subfolder = URL(filePath: "/private/tmp/Example/app", directoryHint: .isDirectory)
        host.git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        client.setListedFiles(["README.md", "app/main.swift", "app/lib/util.swift"])
        let session = WorkspaceSession(rootURL: subfolder, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        try await session.decideTrust(.trusted)

        await waitUntil { session.fileIndex.source == .git && session.fileIndex.fileCount == 2 }
        #expect(paths(session.fileIndex) == ["main.swift", "lib/util.swift"])
        await close(session)
    }

    /// 制限モードと未確認では git を実行せず、走査のまま
    @Test(arguments: [TrustDecision?.none, .restricted])
    func restrictedModeKeepsWalkedIndex(decision: TrustDecision?) async throws {
        host.addFile("a.txt")
        client.setListedFiles(["a.txt"])
        let session = await startSession()
        if let decision {
            try await session.decideTrust(decision)
        }
        await waitUntil { session.fileIndex.state == .ready }
        await emit([item("a.txt")])
        await settle()

        #expect(session.fileIndex.source == .fileSystem)
        #expect(client.listCount == 0)
        #expect(client.otherCallCount == 0)
        #expect(paths(session.fileIndex) == ["a.txt"])
        await close(session)
    }

    /// リポジトリでないフォルダは走査のまま
    @Test func nonRepositoryKeepsWalkedIndex() async throws {
        host.addFile("a.txt")
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.addChangeReceiver(counter)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        try await session.decideTrust(.trusted)
        await waitUntil {
            if case .notRepository = session.repository.state { true } else { false }
        }
        await waitUntil { session.fileIndex.state == .ready }
        await emit([item("a.txt")])
        await waitUntil { session.fileIndex.fileCount == 1 }

        #expect(session.fileIndex.source == .fileSystem)
        #expect(paths(session.fileIndex) == ["a.txt"])
        await close(session)
    }
}

/// メインアクターを譲って、始まった処理を進める
@MainActor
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
