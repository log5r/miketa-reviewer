import DiffCore
import Foundation
import GitKit
import Testing
import WorkspaceKit

private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: WorkspacePath(string)!, scope: .item) }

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

/// リポジトリの状態のモデル（T34。設計 2.5、仕様 GIT-01、WS-06、WS-07、NFR-03、NFR-11）。
///
/// 偽のホストと偽の `GitClient` で確かめる。
@MainActor
struct RepositoryModelTests {
    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
    private let contents = FakeFileContents()
    private let host: FakeWorkspaceHost
    private let clock = ManualClock()
    private let counter = ChangeCounter()

    init() {
        host = FakeWorkspaceHost(fileContents: contents)
    }

    private var git: FakeGitOpener { host.git }
    private var client: FakeGitClient { host.git.client }

    /// リポジトリのあるセッションを作り、監視を始める
    private func startSession(workTree: String = "/private/tmp/Example") async -> WorkspaceSession {
        git.setOutcome(.repository(FakeGit.location(workTree: workTree)))
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.addChangeReceiver(counter)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        return session
    }

    /// 変化を流し、まとめの間隔を進めて、セッションが渡し終えるまで待つ
    private func emit(_ events: [FileSystemEvent], changes: Int) async {
        let before = counter.count
        host.emit(events)
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        await counter.waitForChanges(before + changes)
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    // MARK: - 制限モード（仕様 WS-07、NFR-11）

    /// 未確認と制限モードでは、`.git` や作業ツリーの変化を受けても、リポジトリを開かず git を 1 回も呼ばない
    @Test(arguments: [TrustDecision?.none, .restricted])
    func restrictedModeNeverRunsGit(decision: TrustDecision?) async throws {
        let session = await startSession()
        if let decision {
            try await session.decideTrust(decision)
        }
        await waitUntil { Self.isState(session.repository.state, decision == .restricted ? "restricted" : "unchecked") }

        await emit([item(".git/HEAD"), item(".git/index")], changes: 1)
        await emit([item("a.txt"), item(".git/refs/heads/main")], changes: 2)
        session.repository.refresh()
        await settle()

        #expect(git.openCount == 0)
        #expect(client.statusCount == 0)
        #expect(client.otherCallCount == 0)
        #expect(Self.isState(session.repository.state, decision == .restricted ? "restricted" : "unchecked"))
        await close(session)
    }

    /// 信頼済みにすると、開いて状態を読む
    @Test func trustingStartsLoading() async throws {
        let session = await startSession()
        #expect(Self.isState(session.repository.state, "unchecked"))

        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }

        #expect(git.openCount == 1)
        #expect(client.statusCount == 1)
        let snapshot = try #require(Self.snapshot(of: session.repository.state))
        #expect(snapshot.status.branch.head == .branch("main"))
        #expect(snapshot.mapping.workspacePrefix == [])
        #expect(!session.repository.isRefreshing)
        await close(session)
    }

    /// 開いている最中に取り消されたら、開いた結果を捨て、状態を読まない
    @Test func revokingDuringOpenDiscardsResult() async throws {
        let session = await startSession()
        git.holdOpens()
        try await session.decideTrust(.trusted)
        await git.waitForOpens(1)
        #expect(Self.isState(session.repository.state, "loading"))

        try await session.revokeTrust()
        git.releaseOpens()
        await waitUntil { Self.isState(session.repository.state, "restricted") }
        await settle()

        #expect(client.statusCount == 0)
        #expect(Self.isState(session.repository.state, "restricted"))
        await close(session)
    }

    /// 読み込み済みの後に取り消すと、制限モードになり、その後の変化では git を呼ばない
    @Test func revokingAfterLoadStopsReading() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }

        try await session.revokeTrust()
        // 通知を待たずに届いた変化でも、読み直さない（取り消しは同期に確かめる）
        await emit([item(".git/index")], changes: 1)
        await waitUntil { Self.isState(session.repository.state, "restricted") }
        await emit([item(".git/index"), item("a.txt")], changes: 2)
        await settle()

        #expect(client.statusCount == 1)
        #expect(git.openCount == 1)
        await close(session)
    }

    /// 読み直しの途中で取り消すと、その結果を当てない
    @Test func revokingDuringReloadDiscardsResult() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        client.hold()
        client.setStatus(FakeGit.status(branch: "late"))
        await emit([item(".git/HEAD")], changes: 1)
        await client.waitForStatusCalls(2)

        try await session.revokeTrust()
        client.release(call: 2)
        await waitUntil { Self.isState(session.repository.state, "restricted") }
        await settle()

        #expect(Self.isState(session.repository.state, "restricted"))
        await close(session)
    }

    // MARK: - 読み直し（NFR-03）

    /// 短い間隔の変化は、1 回の読み直しにまとまる。
    ///
    /// 1 回のまとめで `.repository` と `.workTree` の 2 つの変化が続けて届く。同じメインアクターの処理の中で届けば
    /// 読み取りは 1 回だけ始まり、間に読み取りが始まれば、それは次の変化でキャンセルされる。どちらでも、最後まで
    /// 読み終える読み直しは 1 回になる
    @Test func rapidChangesCoalesceIntoOneReload() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        // 読み取りを止めておき、2 つの変化を渡し終えるまで読み終えないようにする
        client.hold()

        await emit([item("a.txt"), item(".git/index"), item("b.txt"), item(".git/HEAD")], changes: 2)
        await client.waitForStatusCalls(2)
        await settle()
        client.release(call: 2)
        client.release(call: 3)
        await waitUntil { !session.repository.isRefreshing }
        await settle()

        #expect((2...3).contains(client.statusCount), "\(client.statusCount)")
        // 最初の読み込みと、まとめた読み直しの 2 回
        #expect(client.uncancelledCount == 2, "\(client.uncancelledCount)")
        #expect(git.openCount == 1)
        await close(session)
    }

    /// 読み直しの途中で次の変化が来たら、古い結果を捨てて読み直す
    @Test func staleReloadResultIsDiscarded() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        client.hold()

        client.setStatus(FakeGit.status(branch: "old"))
        await emit([item(".git/HEAD")], changes: 1)
        await client.waitForStatusCalls(2)
        #expect(session.repository.isRefreshing)

        client.setStatus(FakeGit.status(branch: "new"))
        await emit([item(".git/HEAD")], changes: 1)
        await client.waitForStatusCalls(3)

        // 古い読み直しが後から終わっても当てない
        client.release(call: 2)
        await settle()
        #expect(Self.snapshot(of: session.repository.state)?.status.branch.head == .branch("main"))
        #expect(session.repository.isRefreshing)

        client.release(call: 3)
        await waitUntil { !session.repository.isRefreshing }
        #expect(Self.snapshot(of: session.repository.state)?.status.branch.head == .branch("new"))
        await close(session)
    }

    /// 読み直しの失敗は、読み込み済みの状態を残して `lastRefreshError` に置く。次に読めたら消える
    @Test func reloadFailureKeepsLoadedState() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }

        client.setFailure(FakeGitError(name: "status"))
        await emit([item(".git/index")], changes: 1)
        await waitUntil { session.repository.lastRefreshError != nil }
        #expect(Self.isState(session.repository.state, "loaded"))
        #expect(!session.repository.isRefreshing)

        client.setFailure(nil)
        session.repository.refresh()
        await waitUntil { session.repository.lastRefreshError == nil }
        #expect(client.statusCount == 3)
        await close(session)
    }

    /// 監視を始められなかったときも、信頼済みなら 1 回は状態を読む
    @Test func unavailableWatchStillLoadsOnce() async throws {
        git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        host.failWatch(with: .watchUnavailable)
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        await waitUntil { session.watchStatus == .unavailable }

        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(client.statusCount == 1)
        await close(session)
    }

    // MARK: - リポジトリでない、使えない（仕様 WS-06）

    /// リポジトリでなければ `.notRepository`。`.git` の変化で開き直し、作業ツリーの変化では開き直さない
    @Test func notRepositoryReopensOnGitChange() async throws {
        let session = await startSession()
        git.setOutcome(.notRepository)
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "notRepository") }
        #expect(git.openCount == 1)

        await emit([item("a.txt")], changes: 1)
        await settle()
        #expect(git.openCount == 1)

        git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        await emit([item(".git/HEAD")], changes: 1)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(git.openCount == 2)
        await close(session)
    }

    /// git が見つからない（開けない）ときは理由つきの `.unavailable`。自動では開き直さず、`refresh()` で開き直す
    @Test func gitUnavailableKeepsReason() async throws {
        let session = await startSession()
        git.setOutcome(.failure(FakeGitError(name: "gitNotFound")))
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "unavailable") }
        guard case .unavailable(let error) = session.repository.state else { return }
        #expect(error as? FakeGitError == FakeGitError(name: "gitNotFound"))

        await emit([item(".git/HEAD")], changes: 1)
        await settle()
        #expect(git.openCount == 1)

        git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        session.repository.refresh()
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(git.openCount == 2)
        await close(session)
    }

    // MARK: - 開き直し（T52。仕様 SET-05）

    /// git の実行ファイルの設定が変わったら、読み込み済みでも開き直して状態を読む
    @Test func reopenOpensAgainWhenLoaded() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(git.openCount == 1)

        session.repository.reopen()
        #expect(Self.isState(session.repository.state, "loading"))
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(git.openCount == 2)
        #expect(client.statusCount == 2)
        await close(session)
    }

    /// 使えなかったときも開き直す（設定で使える git を選んだ）
    @Test func reopenRecoversFromUnavailable() async throws {
        let session = await startSession()
        git.setOutcome(.failure(FakeGitError(name: "gitUnsupported")))
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "unavailable") }

        git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        session.repository.reopen()
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(git.openCount == 2)
        await close(session)
    }

    /// 開いている最中に開き直すと、前の結果は捨て、後から開いたものを当てる
    @Test func reopenDuringOpenDiscardsTheFirstResult() async throws {
        let session = await startSession()
        git.holdOpens()
        try await session.decideTrust(.trusted)
        await git.waitForOpens(1)

        git.setOutcome(.notRepository)
        session.repository.reopen()
        await git.waitForOpens(2)
        git.releaseOpens()
        await waitUntil { Self.isState(session.repository.state, "notRepository") }
        await settle()
        #expect(client.statusCount == 0)
        #expect(Self.isState(session.repository.state, "notRepository"))
        await close(session)
    }

    /// 未確認と制限モードでは開かない（git を実行しない。WS-07）
    @Test(arguments: [TrustDecision?.none, .restricted])
    func reopenDoesNothingWhenNotTrusted(decision: TrustDecision?) async throws {
        let session = await startSession()
        if let decision {
            try await session.decideTrust(decision)
        }
        await waitUntil { Self.isState(session.repository.state, decision == .restricted ? "restricted" : "unchecked") }

        session.repository.reopen()
        await settle()
        #expect(git.openCount == 0)
        await close(session)
    }

    /// 最初の状態の読み取りに失敗したら `.unavailable`
    @Test func initialStatusFailureIsUnavailable() async throws {
        let session = await startSession()
        client.setFailure(FakeGitError(name: "status"))
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "unavailable") }

        // 開き直していないので、変化では読まない
        await emit([item(".git/HEAD")], changes: 1)
        await settle()
        #expect(client.statusCount == 1)
        await close(session)
    }

    /// サブフォルダを開いたときは、作業ツリーの根からの要素を持つ
    @Test func subfolderWorkspaceHasPrefix() async throws {
        let session = await startSession(workTree: "/private/tmp")
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        #expect(Self.snapshot(of: session.repository.state)?.mapping.workspacePrefix == ["Example"])
        await close(session)
    }

    /// 作業ツリーがワークスペースのルートを含まないときは `.unavailable(.workspaceOutsideWorkTree)`
    @Test func workTreeOutsideWorkspaceIsUnavailable() async throws {
        let session = await startSession(workTree: "/private/tmp/Example/inner")
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "unavailable") }
        guard case .unavailable(let error) = session.repository.state else { return }
        #expect(error as? RepositoryError == .workspaceOutsideWorkTree)
        #expect(client.statusCount == 0)
        await close(session)
    }

    /// 閉じた後は、信頼済みにしても変化が来ても git を呼ばない
    @Test func closedSessionDoesNotRunGit() async throws {
        let session = await startSession()
        await close(session)
        try await session.decideTrust(.trusted)
        session.repository.refresh()
        await settle()
        #expect(git.openCount == 0)
    }

    // MARK: - 書き込み（T35。設計 2.5、仕様 GIT-02、DF-15）

    /// ステージ、アンステージ、インデックスの項目の書き込みは、クライアントに渡し、終わったら読み直す
    @Test func writesGoToClientAndReload() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        let entry = IndexEdit.Result(bytes: Array("a\n".utf8), origin: .workingTree)
        let expected = ObjectID(hex: String(repeating: "1", count: 40))

        try await session.repository.stage([RepoPath("a.txt")])
        try await session.repository.unstage([RepoPath("b.txt")])
        try await session.repository.writeIndexEntry(entry, path: RepoPath("c.txt"), expected: expected)
        await waitUntil { !session.repository.isRefreshing && client.statusCount >= 2 }

        #expect(client.writes == [
            .stage([RepoPath("a.txt")]),
            .unstage([RepoPath("b.txt")]),
            .indexEntry(entry, path: RepoPath("c.txt"), expected: expected),
        ])
        #expect(client.uncancelledCount >= 2)
        await close(session)
    }

    /// 書き込みが失敗しても、その失敗を投げ、読み直す（途中まで書けた変更を表示に映す）
    @Test func failedWriteThrowsAndReloads() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        client.setWriteFailure(FakeGitError(name: "add"))

        await #expect(throws: FakeGitError(name: "add")) {
            try await session.repository.stage([RepoPath("a.txt")])
        }
        await waitUntil { client.statusCount >= 2 && !session.repository.isRefreshing }
        #expect(Self.isState(session.repository.state, "loaded"))
        await close(session)
    }

    /// 未確認と制限モードでは、書き込みも判定も `notAvailable` を投げ、git を呼ばない
    @Test(arguments: [TrustDecision?.none, .restricted])
    func writesNeedTrust(decision: TrustDecision?) async throws {
        let session = await startSession()
        if let decision {
            try await session.decideTrust(decision)
        }
        let entry = IndexEdit.Result(bytes: [], origin: .workingTree)

        await #expect(throws: RepositoryError.notAvailable) { try await session.repository.stage([RepoPath("a.txt")]) }
        await #expect(throws: RepositoryError.notAvailable) { try await session.repository.unstage([RepoPath("a.txt")]) }
        await #expect(throws: RepositoryError.notAvailable) {
            try await session.repository.writeIndexEntry(entry, path: RepoPath("a.txt"), expected: nil)
        }
        await #expect(throws: RepositoryError.notAvailable) {
            _ = try await session.repository.lineEditingSupport(for: RepoPath("a.txt"))
        }
        await settle()

        #expect(client.writes.isEmpty)
        #expect(client.otherCallCount == 0)
        #expect(git.openCount == 0)
        await close(session)
    }

    /// 書き込みの途中で信頼を取り消しても、始めた書き込みは中断しない（インデックスを書きかけで残さない）。
    /// 取り消した後は読み直さない
    @Test func revokingDuringWriteLetsItFinish() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        client.holdWrites()

        let write = Task { try await session.repository.stage([RepoPath("a.txt")]) }
        await client.waitForWrites(1)
        try await session.revokeTrust()
        client.releaseWrites()
        try await write.value
        await waitUntil { Self.isState(session.repository.state, "restricted") }
        await settle()

        #expect(client.writes == [.stage([RepoPath("a.txt")])])
        #expect(client.statusCount == 1)
        await #expect(throws: RepositoryError.notAvailable) { try await session.repository.stage([RepoPath("b.txt")]) }
        await close(session)
    }

    /// 選択単位の操作ができるかの判定は、クライアントの答えをそのまま返す
    @Test func lineEditingSupportComesFromClient() async throws {
        let session = await startSession()
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }

        #expect(try await session.repository.lineEditingSupport(for: RepoPath("a.txt")) == .supported)
        client.setLineEditingSupport(.unsupported(.filter("lfs")))
        #expect(try await session.repository.lineEditingSupport(for: RepoPath("a.txt")) == .unsupported(.filter("lfs")))
        await close(session)
    }

    // MARK: - 破棄（T36。設計 2.5、5.3 の手順 6、仕様 GIT-03、DF-15、NFR-07）

    /// 読み込み済みのセッション
    private func loadedSession(workTree: String = "/private/tmp/Example") async throws -> WorkspaceSession {
        let session = await startSession(workTree: workTree)
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        return session
    }

    /// 作業ツリー対インデックスの差分
    private func diff(index: String, workTree: String) async throws -> FileDiff {
        let old = DiffText(index)
        let new = DiffText(workTree)
        return FileDiff(old: old, new: new, lines: try await LineDiffer.diff(from: old, to: new))
    }

    /// 記録してから、追跡中のファイルを git で戻し、未追跡をゴミ箱へ移し、選択した行をホストで書く
    @Test func discardRecordsSnapshotFirst() async throws {
        let session = try await loadedSession()
        host.addFile("new.txt")
        contents.setFile("new.txt", "new\n")
        host.addFile("f.txt")
        contents.setFile("f.txt", "A\nb\nC\n")
        let diff = try await diff(index: "a\nb\nc\n", workTree: "A\nb\nC\n")

        let snapshot = try await session.repository.discard([
            .trackedFile(RepoPath("a.txt")),
            .untrackedFile(RepoPath("new.txt")),
            .trackedFile(RepoPath("dir/b.txt")),
            .lines(path: RepoPath("f.txt"), diff: diff, selection: IndexEdit.Selection(changes: diff.lines.changes.prefix(1))),
        ])
        await waitUntil { !session.repository.isRefreshing && client.statusCount >= 2 }

        #expect(snapshot == FakeGit.snapshot)
        #expect(client.writes == [.record(.preDiscard), .discard([RepoPath("a.txt"), RepoPath("dir/b.txt")])])
        #expect(host.operations == [.trash(WorkspacePath("new.txt")!)])
        #expect(contents.data(at: "f.txt") == Data("a\nb\nC\n".utf8))
        await close(session)
    }

    /// 記録に失敗したら、何も破棄しない
    @Test func failedRecordDiscardsNothing() async throws {
        let session = try await loadedSession()
        host.addFile("new.txt")
        contents.setFile("new.txt", "new\n")
        client.setRecordFailure(FakeGitError(name: "record"))

        await #expect(throws: FakeGitError(name: "record")) {
            try await session.repository.discard([.trackedFile(RepoPath("a.txt")), .untrackedFile(RepoPath("new.txt"))])
        }
        #expect(client.writes == [.record(.preDiscard)])
        #expect(host.operations.isEmpty)
        #expect(contents.data(at: "new.txt") != nil)
        await close(session)
    }

    /// 作業ツリーのファイルが差分を計算したときと違えば、書かずに `workingTreeChanged`
    @Test func changedFileIsNotOverwritten() async throws {
        let session = try await loadedSession()
        host.addFile("f.txt")
        contents.setFile("f.txt", "A\nb\nC\nD\n")
        let diff = try await diff(index: "a\nb\nc\n", workTree: "A\nb\nC\n")

        await #expect(throws: RepositoryError.workingTreeChanged(RepoPath("f.txt"))) {
            try await session.repository.discard([
                .lines(path: RepoPath("f.txt"), diff: diff, selection: IndexEdit.Selection(changes: diff.lines.changes)),
            ])
        }
        #expect(contents.data(at: "f.txt") == Data("A\nb\nC\nD\n".utf8))
        await close(session)
    }

    /// ワークスペースの外の未追跡ファイルと選択した行は、記録する前に断る（ホストで扱えない）
    @Test func pathsOutsideWorkspaceAreRejectedBeforeRecording() async throws {
        let session = try await loadedSession(workTree: "/private/tmp")
        let diff = try await diff(index: "a\n", workTree: "b\n")

        await #expect(throws: RepositoryError.outsideWorkspace(RepoPath("other.txt"))) {
            try await session.repository.discard([.trackedFile(RepoPath("Example/a.txt")), .untrackedFile(RepoPath("other.txt"))])
        }
        await #expect(throws: RepositoryError.outsideWorkspace(RepoPath("other/f.txt"))) {
            try await session.repository.discard([
                .lines(path: RepoPath("other/f.txt"), diff: diff, selection: IndexEdit.Selection(changes: diff.lines.changes)),
            ])
        }
        #expect(client.writes.isEmpty)

        // ワークスペースの中なら、前置きを取り除いたパスで扱う
        host.addFile("new.txt")
        contents.setFile("new.txt", "new\n")
        try await session.repository.discard([.untrackedFile(RepoPath("Example/new.txt"))])
        #expect(host.operations == [.trash(WorkspacePath("new.txt")!)])
        await close(session)
    }

    /// 信頼済みでなければ、記録も破棄もしない
    @Test func discardNeedsTrust() async throws {
        let session = await startSession()
        try await session.decideTrust(.restricted)

        await #expect(throws: RepositoryError.notAvailable) {
            try await session.repository.discard([.trackedFile(RepoPath("a.txt"))])
        }
        #expect(client.writes.isEmpty)
        await close(session)
    }

    // MARK: - 選んだ変更の操作（T46。設計 2.5 の選択単位の入口。仕様 DF-15、GIT-03）

    private static let indexID = ObjectID(hex: String(repeating: "2", count: 40))!

    private func basis(
        _ comparison: DiffComparison, path: String = "f.txt", indexID: ObjectID? = indexID,
        oldExists: Bool = true, newExists: Bool = true, isUntracked: Bool = false
    ) -> DiffEditBasis {
        DiffEditBasis(path: RepoPath(path), comparison: comparison, indexID: indexID, oldExists: oldExists, newExists: newExists, isUntracked: isUntracked)
    }

    /// ステージは、選んだ変更を当てた内容を、計算したときのインデックスの oid と照合して書く。アンステージも同じ
    @Test func stagingSelectedLinesWritesTheIndexEntry() async throws {
        let session = try await loadedSession()
        let diff = try await diff(index: "a\nb\nc\n", workTree: "A\nb\nC\n")
        let first = IndexEdit.Selection(changes: diff.lines.changes.prefix(1))

        let staged = try await session.repository.apply(.stage, to: diff, basis: basis(.workingTreeToIndex), selection: first)
        let unstaged = try await session.repository.apply(.unstage, to: diff, basis: basis(.indexToHead), selection: first)

        #expect(staged == nil)
        #expect(unstaged == nil)
        #expect(client.writes == [
            .indexEntry(IndexEdit.Result(bytes: Array("A\nb\nc\n".utf8), origin: .workingTree), path: RepoPath("f.txt"), expected: Self.indexID),
            .indexEntry(IndexEdit.Result(bytes: Array("a\nb\nC\n".utf8), origin: .repository), path: RepoPath("f.txt"), expected: Self.indexID),
        ])
        await close(session)
    }

    /// 行の選択（並列表示の 1 行）は、その行の変更だけを当てる。文脈の行だけの選択は何もしない
    @Test func rowSelectionAppliesOnlyChangedLines() async throws {
        let session = try await loadedSession()
        let diff = try await diff(index: "a\nb\nc\n", workTree: "a\nB\nc\nd\n")
        let rows = DiffRowBuilder.rows(for: diff, layout: .sideBySide, context: 3).rows

        let calls = client.otherCallCount
        let contextOnly = IndexEdit.Selection(rows: rows.filter { if case .context = $0 { true } else { false } }, in: diff.lines)
        #expect(try await session.repository.apply(.stage, to: diff, basis: basis(.workingTreeToIndex), selection: contextOnly) == nil)
        #expect(client.writes.isEmpty)
        #expect(client.otherCallCount == calls)

        let added = IndexEdit.Selection(rows: [.added(new: 3)], in: diff.lines)
        try await session.repository.apply(.stage, to: diff, basis: basis(.workingTreeToIndex), selection: added)
        #expect(client.writes == [
            .indexEntry(IndexEdit.Result(bytes: Array("a\nb\nc\nd\n".utf8), origin: .workingTree), path: RepoPath("f.txt"), expected: Self.indexID),
        ])
        await close(session)
    }

    /// 変更のすべてを選び、片側の内容がない（削除、追加）ときは、空のファイルを書かずにファイル単位で操作する
    @Test func wholeAdditionsAndDeletionsUseFileOperations() async throws {
        let session = try await loadedSession()
        // ファイル単位の操作は選択単位の判定を通さない（通れば断られる）
        client.setLineEditingSupport(.unsupported(.symbolicLink))
        let deleted = try await diff(index: "a\n", workTree: "")
        let all = IndexEdit.Selection(changes: deleted.lines.changes)
        try await session.repository.apply(.stage, to: deleted, basis: basis(.workingTreeToIndex, newExists: false), selection: all)

        let added = try await diff(index: "", workTree: "a\n")
        try await session.repository.apply(
            .unstage, to: added, basis: basis(.indexToHead, oldExists: false), selection: IndexEdit.Selection(changes: added.lines.changes)
        )
        // ステージ済みの削除（インデックスに項目がない）
        try await session.repository.apply(
            .unstage, to: deleted, basis: basis(.indexToHead, indexID: nil, newExists: false), selection: all
        )
        await waitUntil { !session.repository.isRefreshing }

        #expect(client.writes == [.stage([RepoPath("f.txt")]), .unstage([RepoPath("f.txt")]), .unstage([RepoPath("f.txt")])])
        await close(session)
    }

    /// 破棄は記録してから書く。未追跡のファイルの変更をすべて破棄すると、空のファイルを残さずゴミ箱へ移す
    @Test func discardingSelectedLinesRecordsFirst() async throws {
        let session = try await loadedSession()
        host.addFile("f.txt")
        contents.setFile("f.txt", "A\nb\nC\n")
        let modified = try await diff(index: "a\nb\nc\n", workTree: "A\nb\nC\n")

        let snapshot = try await session.repository.apply(
            .discard, to: modified, basis: basis(.workingTreeToIndex), selection: IndexEdit.Selection(changes: modified.lines.changes.suffix(1))
        )
        #expect(snapshot == FakeGit.snapshot)
        #expect(contents.data(at: "f.txt") == Data("A\nb\nc\n".utf8))

        host.addFile("new.txt")
        contents.setFile("new.txt", "new\n")
        let untracked = try await diff(index: "", workTree: "new\n")
        try await session.repository.apply(
            .discard, to: untracked, basis: basis(.workingTreeToIndex, path: "new.txt", indexID: nil, oldExists: false, isUntracked: true),
            selection: IndexEdit.Selection(changes: untracked.lines.changes)
        )
        #expect(client.writes == [.record(.preDiscard), .discard([]), .record(.preDiscard), .discard([])])
        #expect(host.operations == [.trash(WorkspacePath("new.txt")!)])
        // 破棄の前に、インデックスの項目が計算したときのままかを確かめた
        #expect(client.indexChecks == [
            FakeIndexCheck(path: RepoPath("f.txt"), expected: Self.indexID),
            FakeIndexCheck(path: RepoPath("new.txt"), expected: nil),
        ])
        await close(session)
    }

    /// 計算した後にインデックスが変わったら、選択した行を破棄しない（計算したときのインデックスの内容へ戻してしまうため）
    @Test func discardingIsRejectedWhenTheIndexChanged() async throws {
        let session = try await loadedSession()
        host.addFile("f.txt")
        contents.setFile("f.txt", "A\nb\nC\n")
        let modified = try await diff(index: "a\nb\nc\n", workTree: "A\nb\nC\n")
        client.setIndexChanged(RepoPath("f.txt"))

        await #expect(throws: GitIndexError.indexChanged(RepoPath("f.txt"))) {
            try await session.repository.apply(
                .discard, to: modified, basis: basis(.workingTreeToIndex), selection: IndexEdit.Selection(changes: modified.lines.changes)
            )
        }
        #expect(client.writes.isEmpty)
        #expect(contents.data(at: "f.txt") == Data("A\nb\nC\n".utf8))
        await close(session)
    }

    /// 表示した後に未追跡のファイルが変わったら、まとめてゴミ箱へ移さない
    @Test func discardingAnUntrackedFileChecksItsContents() async throws {
        let session = try await loadedSession()
        host.addFile("new.txt")
        contents.setFile("new.txt", "new\nmore\n")
        let shown = try await diff(index: "", workTree: "new\n")
        let untrackedBasis = basis(.workingTreeToIndex, path: "new.txt", indexID: nil, oldExists: false, isUntracked: true)

        await #expect(throws: RepositoryError.workingTreeChanged(RepoPath("new.txt"))) {
            try await session.repository.apply(.discard, to: shown, basis: untrackedBasis, selection: IndexEdit.Selection(changes: shown.lines.changes))
        }
        #expect(host.operations.isEmpty)
        #expect(contents.data(at: "new.txt") == Data("new\nmore\n".utf8))

        // ほかでステージされて追跡中になった
        contents.setFile("new.txt", "new\n")
        client.setIndexChanged(RepoPath("new.txt"))
        await #expect(throws: GitIndexError.indexChanged(RepoPath("new.txt"))) {
            try await session.repository.apply(.discard, to: shown, basis: untrackedBasis, selection: IndexEdit.Selection(changes: shown.lines.changes))
        }
        #expect(host.operations.isEmpty)
        await close(session)
    }

    /// 両側の改行の単位が違う（UTF-8 と UTF-16 の間でエンコーディングが変わった）差分は、止まらずに断る
    @Test func encodingChangesAreRejected() async throws {
        let session = try await loadedSession()
        let old = DiffText(bytes: Array("a\n".utf8))
        let new = DiffText(bytes: [0x62, 0x00, 0x0A, 0x00], unit: .utf16LittleEndian)
        let diff = FileDiff(old: old, new: new, lines: try await LineDiffer.diff(from: old, to: new))
        let all = IndexEdit.Selection(changes: diff.lines.changes)

        for operation in [DiffLineOperation.stage, .discard] {
            await #expect(throws: GitIndexError.lineEditingUnsupported(RepoPath("f.txt"), .encodingChanged)) {
                try await session.repository.apply(operation, to: diff, basis: basis(.workingTreeToIndex), selection: all)
            }
        }
        await #expect(throws: GitIndexError.lineEditingUnsupported(RepoPath("f.txt"), .encodingChanged)) {
            try await session.repository.apply(.unstage, to: diff, basis: basis(.indexToHead), selection: all)
        }
        #expect(client.writes.isEmpty)
        await close(session)
    }

    /// 比較対象で使えない操作と、選択単位を許さないファイルは、何も書かずに断る
    @Test func unavailableOperationsAreRejected() async throws {
        let session = try await loadedSession()
        let diff = try await diff(index: "a\n", workTree: "b\n")
        let all = IndexEdit.Selection(changes: diff.lines.changes)

        await #expect(throws: RepositoryError.notAvailable) {
            try await session.repository.apply(.unstage, to: diff, basis: basis(.workingTreeToIndex), selection: all)
        }
        await #expect(throws: RepositoryError.notAvailable) {
            try await session.repository.apply(.stage, to: diff, basis: basis(.workingTreeToHead), selection: all)
        }
        client.setLineEditingSupport(.unsupported(.filter("lfs")))
        await #expect(throws: GitIndexError.lineEditingUnsupported(RepoPath("f.txt"), .filter("lfs"))) {
            try await session.repository.apply(.stage, to: diff, basis: basis(.workingTreeToIndex), selection: all)
        }
        await #expect(throws: GitIndexError.lineEditingUnsupported(RepoPath("f.txt"), .filter("lfs"))) {
            try await session.repository.apply(.discard, to: diff, basis: basis(.workingTreeToIndex), selection: all)
        }
        #expect(client.writes.isEmpty)
        await close(session)
    }

    // MARK: - コミット、進行中の操作、init（T37。仕様 GIT-04、GIT-09、GIT-10）

    /// コミットと続行はクライアントに渡し、終わったら読み直す。メッセージの取得は読むだけ
    @Test func commitAndControlReload() async throws {
        let session = try await loadedSession()
        let request = CommitRequest(message: "subject\n\nbody\n", amend: true, signOff: true)

        #expect(try await session.repository.commit(request) == FakeGit.commit)
        #expect(try await session.repository.control(.rebase, .skip) == .finished)
        #expect(try await session.repository.headCommitMessage() == "head message\n")
        #expect(try await session.repository.mergeMessage() == nil)
        await waitUntil { !session.repository.isRefreshing && client.statusCount >= 2 }

        #expect(client.writes == [.commit(request), .control(.rebase, .skip)])
        await close(session)
    }

    /// リポジトリでないフォルダで init すると、開き直して読み込み済みになる
    @Test func initializeOpensRepository() async throws {
        let session = await startSession()
        git.setOutcome(.notRepository)
        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "notRepository") }

        try await session.repository.initializeRepository()
        await waitUntil { Self.isState(session.repository.state, "loaded") }

        #expect(git.initializeCount == 1)
        #expect(git.openCount == 2)
        await close(session)
    }

    /// init は、信頼済みでリポジトリでないときだけ。失敗したら投げ、リポジトリでないままにする
    @Test func initializeOnlyWhenNotRepository() async throws {
        let session = await startSession()
        git.setOutcome(.notRepository)
        await #expect(throws: RepositoryError.notAvailable) { try await session.repository.initializeRepository() }

        try await session.decideTrust(.trusted)
        await waitUntil { Self.isState(session.repository.state, "notRepository") }
        git.setInitializeFailure(FakeGitError(name: "init"))
        await #expect(throws: FakeGitError(name: "init")) { try await session.repository.initializeRepository() }
        #expect(Self.isState(session.repository.state, "notRepository"))
        #expect(git.openCount == 1)

        git.setInitializeFailure(nil)
        try await session.repository.initializeRepository()
        await waitUntil { Self.isState(session.repository.state, "loaded") }
        // 読み込み済みでは、もう init しない
        await #expect(throws: RepositoryError.notAvailable) { try await session.repository.initializeRepository() }
        #expect(git.initializeCount == 2)
        await close(session)
    }

    // MARK: - ブランチ（T38。仕様 GIT-05）

    /// 切り替えと作成はクライアントに渡して読み直す。一覧と名前の検査は読むだけ
    @Test func branchOperations() async throws {
        let session = try await loadedSession()

        #expect(try await session.repository.branches().map(\.name) == ["refs/heads/main"])
        #expect(try await session.repository.isValidBranchName("feature"))
        try await session.repository.createBranch("feature", switchingTo: true)
        try await session.repository.switchBranch("main")
        await waitUntil { !session.repository.isRefreshing && client.statusCount >= 2 }

        #expect(client.writes == [.createBranch("feature", switchingTo: true), .switchBranch("main")])
        await close(session)
    }

    /// 信頼済みでなければ、一覧も切り替えもしない
    @Test func branchOperationsNeedTrust() async throws {
        let session = await startSession()
        await #expect(throws: RepositoryError.notAvailable) { _ = try await session.repository.branches() }
        await #expect(throws: RepositoryError.notAvailable) { try await session.repository.switchBranch("main") }
        #expect(client.writes.isEmpty)
        #expect(client.otherCallCount == 0)
        await close(session)
    }

    // MARK: - リモート（T39。仕様 GIT-06、GIT-08）

    /// fetch、pull、push はクライアントのストリームを流し直し、終わったら読み直す
    @Test func remoteOperationsRelayEventsAndReload() async throws {
        let session = try await loadedSession()
        let progress = RemoteEvent.progress(try #require(RemoteProgress(parsing: FakeGitClient.progressLine)))
        let request = PushRequest(remote: "origin", branch: "main", setsUpstream: true)
        client.setPullStop(.merge)

        #expect(try await session.repository.remotes() == ["origin"])
        #expect(try await collect(session.repository.fetch()) == [progress])
        #expect(try await collect(session.repository.pull()) == [progress, .stopped(.merge)])
        #expect(try await collect(session.repository.push(request)) == [progress])
        await waitUntil { !session.repository.isRefreshing && client.statusCount >= 2 }

        #expect(client.writes == [.fetch, .pull, .push(request)])
        await close(session)
    }

    /// 失敗はそのまま流し、読み直す
    @Test func remoteFailureIsRelayed() async throws {
        let session = try await loadedSession()
        let before = client.statusCount
        client.setWriteFailure(FakeGitError(name: "rejected"))

        await #expect(throws: FakeGitError(name: "rejected")) {
            _ = try await collect(session.repository.push(PushRequest(remote: "origin", branch: "main")))
        }
        await waitUntil { client.statusCount > before }
        await close(session)
    }

    /// 消費をやめると、クライアントのストリームの消費もやめる（git が止まる）
    @Test func cancellingRemoteOperationCancelsClientStream() async throws {
        let session = try await loadedSession()
        client.holdWrites()
        let stream = try session.repository.fetch()
        let consumer = Task { try await collect(stream) }
        await client.waitForWrites(1)

        consumer.cancel()
        _ = await consumer.result

        await waitUntil { client.remoteTerminations == 1 }
        client.releaseWrites()
        await close(session)
    }

    /// 信頼済みでなければ、git を呼ばない
    @Test func remoteOperationsNeedTrust() async throws {
        let session = await startSession()
        await #expect(throws: RepositoryError.notAvailable) { _ = try await session.repository.remotes() }
        #expect(throws: RepositoryError.notAvailable) { _ = try session.repository.fetch() }
        #expect(throws: RepositoryError.notAvailable) { _ = try session.repository.pull() }
        #expect(throws: RepositoryError.notAvailable) {
            _ = try session.repository.push(PushRequest(remote: "origin", branch: "main"))
        }
        #expect(client.writes.isEmpty)
        #expect(client.otherCallCount == 0)
        await close(session)
    }

    private func collect(_ stream: AsyncThrowingStream<RemoteEvent, any Error>) async throws -> [RemoteEvent] {
        var events: [RemoteEvent] = []
        for try await event in stream {
            events.append(event)
        }
        return events
    }

    // MARK: - 手助け

    private static func isState(_ state: RepositoryState, _ name: String) -> Bool {
        switch state {
        case .unchecked: name == "unchecked"
        case .restricted: name == "restricted"
        case .notRepository: name == "notRepository"
        case .unavailable: name == "unavailable"
        case .loading: name == "loading"
        case .loaded: name == "loaded"
        }
    }

    private static func snapshot(of state: RepositoryState) -> RepositorySnapshot? {
        if case .loaded(let snapshot) = state { snapshot } else { nil }
    }
}

/// パスの変換（T34。設計 3.5）
struct RepositoryPathMappingTests {
    @Test func sameRootHasNoPrefix() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo/", directoryHint: .isDirectory)
        ))
        #expect(mapping.workspacePrefix == [])
        #expect(mapping.repoPath(for: WorkspacePath("src/a.txt")!) == RepoPath("src/a.txt"))
        #expect(mapping.workspacePath(for: RepoPath("src/a.txt")) == WorkspacePath("src/a.txt"))
    }

    @Test func subfolderAddsAndRemovesPrefix() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/packages/app", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        #expect(mapping.workspacePrefix == ["packages", "app"])
        #expect(mapping.repoPath(for: WorkspacePath("main.swift")!) == RepoPath("packages/app/main.swift"))
        #expect(mapping.repoPath(for: .root) == RepoPath("packages/app"))
        #expect(mapping.workspacePath(for: RepoPath("packages/app/main.swift")) == WorkspacePath("main.swift"))
        #expect(mapping.workspacePath(for: RepoPath("packages/app")) == .root)
        // ワークスペースの外
        #expect(mapping.workspacePath(for: RepoPath("packages/lib/a.swift")) == nil)
        #expect(mapping.workspacePath(for: RepoPath("packages/application.txt")) == nil)
        #expect(mapping.workspacePath(for: RepoPath("README.md")) == nil)
    }

    @Test func workTreeInsideWorkspaceIsRejected() {
        #expect(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo/sub", directoryHint: .isDirectory)
        ) == nil)
        #expect(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/other", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ) == nil)
        // 名前の途中で一致するだけのものは含まない
        #expect(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repository", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ) == nil)
    }

    /// UTF-8 として解釈できないパスは、ワークスペースのパスにしない
    @Test func nonUTF8PathHasNoWorkspacePath() {
        let mapping = RepositoryPathMapping(workspacePrefix: [])
        #expect(mapping.workspacePath(for: RepoPath(bytes: [0x61, 0xFF, 0x62])) == nil)
    }

    /// 無視したディレクトリの末尾の `/` は除く
    @Test func trailingSlashIsRemoved() {
        let mapping = RepositoryPathMapping(workspacePrefix: ["sub"])
        #expect(mapping.workspacePath(for: RepoPath("sub/build/")) == WorkspacePath("build"))
        #expect(mapping.workspacePath(for: RepoPath("sub/")) == .root)
    }

    /// リポジトリのパスは NFC にする。ワークスペースのパスとの比較は NFC と NFD を同じに扱う
    @Test func unicodeNormalization() throws {
        let decomposed = "cafe\u{301}"
        let precomposed = "caf\u{E9}"
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/\(decomposed)", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        #expect(mapping.repoPath(for: WorkspacePath("\(decomposed).txt")!) == RepoPath("\(precomposed)/\(precomposed).txt"))
        #expect(mapping.workspacePath(for: RepoPath("\(precomposed)/a.txt")) == WorkspacePath("a.txt"))
        // 作業ツリーの根が NFC で、ルートが NFD でも含むと判定する
        #expect(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/\(decomposed)/sub", directoryHint: .isDirectory),
            workTree: URL(filePath: "/\(precomposed)", directoryHint: .isDirectory)
        )?.workspacePrefix == ["sub"])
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
