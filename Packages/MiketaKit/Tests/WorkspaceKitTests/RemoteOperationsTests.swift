import Foundation
import GitKit
import Testing
import WorkspaceKit

/// fetch・pull・push とブランチの切り替え・作成のモデル（T48。設計 2.3 の「ブランチピッカーとリモート操作」。
/// 仕様 GIT-05〜GIT-08、計画 2 の K11）。偽のホストと偽の `GitClient` で確かめる
@MainActor
struct RemoteOperationsTests {
    private static let head = ObjectID(hex: String(repeating: "1", count: 40))!
    private static let remoteHead = ObjectID(hex: String(repeating: "2", count: 40))!

    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
    private let host = FakeWorkspaceHost(fileContents: FakeFileContents())
    private let clock = ManualClock()

    private var client: FakeGitClient { host.git.client }

    private static func status(
        head: BranchStatus.Head = .branch("main"), commit: ObjectID? = head,
        upstream: String? = "origin/main", aheadBehind: AheadBehind? = AheadBehind(ahead: 1, behind: 0)
    ) -> RepositoryStatus {
        RepositoryStatus(branch: BranchStatus(head: head, commit: commit, upstream: upstream, aheadBehind: aheadBehind), entries: [])
    }

    /// 状態を `status` にして読み込んだセッションを作り、ブランチの一覧を読み終えるまで待つ
    private func loadedSession(_ status: RepositoryStatus = status()) async throws -> WorkspaceSession {
        host.git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        client.setStatus(status)
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        try await session.decideTrust(.trusted)
        await waitUntil { if case .loaded = session.repository.state { true } else { false } }
        await waitUntil { session.remote.remotes != nil }
        return session
    }

    /// 状態を変えて読み直させ、読み込み終えるまで待つ
    private func reload(_ session: WorkspaceSession, to status: RepositoryStatus) async {
        client.setStatus(status)
        session.repository.refresh()
        await waitUntil {
            if case .loaded(let snapshot) = session.repository.state { snapshot.status == status } else { false }
        }
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    // MARK: - 可否

    /// 読み込み済みでなければ、どのコマンドも実行できない
    @Test func commandsNeedLoadedRepository() async throws {
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        for command in SourceControlCommand.allCases {
            #expect(session.remote.blocker(for: command) == .unavailable)
        }
        await close(session)
    }

    /// 上流とリモートがあるブランチでは、すべてのコマンドを実行できる
    @Test func commandsAreAvailableOnBranchWithUpstream() async throws {
        let session = try await loadedSession()
        for command in SourceControlCommand.allCases {
            #expect(session.remote.blocker(for: command) == nil)
        }
        await close(session)
    }

    /// 上流がない、上流が消えた、detached、リモートがない、最初のコミットの前の理由
    @Test func blockersFollowBranchAndRemotes() async throws {
        let session = try await loadedSession(Self.status(upstream: nil, aheadBehind: nil))
        let remote = session.remote
        #expect(remote.blocker(for: .pull) == .noUpstream)
        #expect(remote.blocker(for: .push) == nil)

        await reload(session, to: Self.status(upstream: "origin/gone", aheadBehind: nil))
        #expect(remote.blocker(for: .pull) == .upstreamGone)

        await reload(session, to: Self.status(head: .detached))
        #expect(remote.blocker(for: .pull) == .detachedHead)
        #expect(remote.blocker(for: .push) == .detachedHead)
        #expect(remote.blocker(for: .forcePush) == .detachedHead)
        #expect(remote.blocker(for: .fetch) == nil)
        #expect(remote.blocker(for: .switchBranch) == nil)

        await reload(session, to: Self.status(commit: nil, upstream: nil, aheadBehind: nil))
        #expect(remote.blocker(for: .createBranch) == .noCommit)

        client.setRemotes([])
        await remote.refreshRefs()
        // 直前の読み直しで変わったブランチの見出しは、購読から遅れて届き、別の読み直しを始める。それがこの読み直しの
        // 途中で始まると、こちらの結果は捨てられる。後から始めた読み直しが当たるまで待つ
        await waitUntil { remote.remotes == [] }
        #expect(remote.blocker(for: .fetch) == .noRemote)
        #expect(remote.blocker(for: .push) == .noRemote)
        await close(session)
    }

    /// リモート操作の最中は、ほかのコマンドとコミットを実行できない。同時に始めようとすると断る
    @Test func operationsAreExclusive() async throws {
        let session = try await loadedSession()
        client.holdPush()
        let remote = session.remote
        let composer = CommitComposer(repository: session.repository, remote: remote)
        composer.subject = "Fix"

        let task = Task { try await remote.push(force: false, prompts: RemotePrompts()) }
        await waitUntil { if case .running(.push, .some) = remote.activity { true } else { false } }
        for command in SourceControlCommand.allCases {
            #expect(remote.blocker(for: command) == .busy)
        }
        #expect(composer.blocker == .unavailable)
        await #expect(throws: RemoteOperationError.busy) { _ = try await remote.fetch() }

        client.releasePush()
        #expect(try await task.value == .completed)
        #expect(remote.activity == .idle)
        await close(session)
    }

    // MARK: - ブランチの一覧

    /// 読み込むとブランチの一覧とリモートを読み、ブランチの見出しが変わると読み直す
    @Test func refsFollowBranchChanges() async throws {
        let topic = Ref(name: "refs/heads/topic", target: Self.head)
        client.setRefs([topic])
        let session = try await loadedSession()
        #expect(session.remote.refs == [topic])
        #expect(session.remote.remotes == ["origin"])

        let main = Ref(name: "refs/heads/main", target: Self.head, isHead: true)
        client.setRefs([main, topic])
        await reload(session, to: Self.status(head: .branch("topic")))
        await waitUntil { session.remote.refs.count == 2 }
        #expect(session.remote.refs == [main, topic])
        await close(session)
    }

    // MARK: - fetch と pull

    /// fetch は進捗を活動に入れ、終わったら空きに戻る
    @Test func fetchCompletes() async throws {
        let session = try await loadedSession()
        #expect(try await session.remote.fetch() == .completed)
        #expect(client.writes == [.fetch])
        #expect(session.remote.activity == .idle)
        await close(session)
    }

    /// pull が競合で止まったら、その操作を返す
    @Test func pullReportsStop() async throws {
        let session = try await loadedSession()
        client.setPullStop(.merge)
        #expect(try await session.remote.pull() == .stopped(.merge))
        #expect(client.writes == [.pull])
        await close(session)
    }

    // MARK: - キャンセル

    /// `cancel()`（ツールバーの中止）で git を止め、`.cancelled` を返す
    @Test func cancelStopsOperation() async throws {
        let session = try await loadedSession()
        client.holdPush()
        let remote = session.remote
        let task = Task { try await remote.push(force: false, prompts: RemotePrompts()) }
        await waitUntil { if case .running(.push, .some) = remote.activity { true } else { false } }
        #expect(remote.activity == .running(.push, RemoteProgress(parsing: FakeGitClient.progressLine)))

        remote.cancel()
        #expect(try await task.value == .cancelled)
        await waitUntil { client.remoteTerminations == 1 }
        #expect(remote.activity == .idle)
        client.releasePush()
        await close(session)
    }

    /// 呼んだ Task をキャンセルしても止まる
    @Test func cancellingCallerStopsOperation() async throws {
        let session = try await loadedSession()
        client.holdPush()
        let remote = session.remote
        let task = Task { try await remote.push(force: false, prompts: RemotePrompts()) }
        await waitUntil { if case .running(.push, .some) = remote.activity { true } else { false } }

        task.cancel()
        #expect(try await task.value == .cancelled)
        await waitUntil { client.remoteTerminations == 1 }
        #expect(remote.activity == .idle)
        client.releasePush()
        await close(session)
    }

    // MARK: - プッシュ

    /// 上流があれば上流へ、なければ K11 の既定のリモートに上流を設定してプッシュする
    @Test func pushUsesDestination() async throws {
        let session = try await loadedSession()
        #expect(try await session.remote.push(force: false, prompts: RemotePrompts()) == .completed)
        await reload(session, to: Self.status(head: .branch("topic"), upstream: nil, aheadBehind: nil))
        #expect(try await session.remote.push(force: false, prompts: RemotePrompts()) == .completed)
        #expect(client.writes == [
            .push(PushRequest(remote: "origin", branch: "main")),
            .push(PushRequest(remote: "origin", branch: "topic", setsUpstream: true)),
        ])
        await close(session)
    }

    /// 既定のリモートを決められなければ選ばせ、キャンセルしたら何もしない。リモートがなければ理由を投げる
    @Test func pushAsksForRemote() async throws {
        let session = try await loadedSession(Self.status(upstream: nil, aheadBehind: nil))
        client.setRemotes(["a", "b"])
        #expect(try await session.remote.push(force: false, prompts: RemotePrompts(chooseRemote: { _ in nil })) == .cancelled)
        #expect(try await session.remote.push(force: false, prompts: RemotePrompts(chooseRemote: { _ in "b" })) == .completed)
        #expect(client.writes == [.push(PushRequest(remote: "b", branch: "main", setsUpstream: true))])

        client.setRemotes([])
        await #expect(throws: RemoteOperationError.cannotPush(.noRemote)) {
            _ = try await session.remote.push(force: false, prompts: RemotePrompts())
        }
        await close(session)
    }

    /// 強制プッシュは必ず確かめ、断られたら何もしない。期待する値はリモート追跡ブランチ
    @Test func forcePushAlwaysConfirms() async throws {
        let session = try await loadedSession()
        client.setRefs([
            Ref(name: "refs/heads/main", target: Self.head, isHead: true),
            Ref(name: "refs/remotes/origin/main", target: Self.remoteHead),
        ])
        let confirmed = Box<[PushRequest]>([])
        let declining = RemotePrompts(confirmForcePush: { request in
            confirmed.value.append(request)
            return false
        })
        #expect(try await session.remote.push(force: true, prompts: declining) == .cancelled)
        #expect(client.writes.isEmpty)

        let accepting = RemotePrompts(confirmForcePush: { request in
            confirmed.value.append(request)
            return true
        })
        #expect(try await session.remote.push(force: true, prompts: accepting) == .completed)
        let expected = PushRequest(remote: "origin", branch: "main", force: .withLease(expected: Self.remoteHead))
        #expect(confirmed.value == [expected, expected])
        #expect(client.writes == [.push(expected)])
        await close(session)
    }

    /// リモート追跡ブランチがなければ、相手のブランチがないことを期待する
    @Test func forcePushWithoutTrackingBranchExpectsNoBranch() async throws {
        let session = try await loadedSession(Self.status(upstream: nil, aheadBehind: nil))
        let prompts = RemotePrompts(confirmForcePush: { _ in true })
        #expect(try await session.remote.push(force: true, prompts: prompts) == .completed)
        #expect(client.writes == [.push(PushRequest(remote: "origin", branch: "main", setsUpstream: true, force: .withLease(expected: nil)))])
        await close(session)
    }

    /// non-fast-forward で拒否されたら知らせ、強制プッシュを選ばなければやめる。選べば確かめてから強制プッシュする
    @Test func rejectionOffersForcePush() async throws {
        let session = try await loadedSession()
        client.setRejectsPush(true)
        let offers = Box(0)
        let confirmations = Box(0)
        let declining = RemotePrompts(
            confirmForcePush: { _ in
                confirmations.value += 1
                return true
            },
            offerForcePush: { _, error in
                offers.value += 1
                #expect(error is FakeRemoteRejection)
                return false
            }
        )
        #expect(try await session.remote.push(force: false, prompts: declining) == .cancelled)
        #expect(offers.value == 1)
        #expect(confirmations.value == 0)

        let accepting = RemotePrompts(
            confirmForcePush: { _ in
                confirmations.value += 1
                return true
            },
            offerForcePush: { _, _ in
                offers.value += 1
                return true
            }
        )
        #expect(try await session.remote.push(force: false, prompts: accepting) == .completed)
        #expect(offers.value == 2)
        #expect(confirmations.value == 1)
        let plain = PushRequest(remote: "origin", branch: "main")
        #expect(client.writes == [
            .push(plain), .push(plain),
            .push(PushRequest(remote: "origin", branch: "main", force: .withLease(expected: nil))),
        ])
        await close(session)
    }

    /// 分類できない失敗は、強制プッシュを勧めずにそのまま投げる
    @Test func otherPushFailuresAreThrown() async throws {
        let session = try await loadedSession()
        client.setPushFailure(FakeGitError(name: "network"))
        let offered = Box(false)
        let prompts = RemotePrompts(offerForcePush: { _, _ in
            offered.value = true
            return true
        })
        await #expect(throws: FakeGitError(name: "network")) { _ = try await session.remote.push(force: false, prompts: prompts) }
        #expect(!offered.value)
        #expect(session.remote.activity == .idle)
        await close(session)
    }

    /// コミットしてプッシュも同じ流れで、拒否の知らせで強制プッシュを選ばなければコミットだけが残る（H5）
    @Test func commitAndPushUsesSameRejectionFlow() async throws {
        let session = try await loadedSession(RepositoryStatus(
            branch: BranchStatus(head: .branch("main"), commit: Self.head, upstream: "origin/main", aheadBehind: AheadBehind(ahead: 0, behind: 0)),
            entries: [.tracked(TrackedChange(
                path: RepoPath("a.txt"), staged: .modified, unstaged: nil,
                headMode: .regular, indexMode: .regular, worktreeMode: .regular, headID: Self.head, indexID: Self.head
            ))]
        ))
        client.setRejectsPush(true)
        let composer = CommitComposer(repository: session.repository, remote: session.remote)
        composer.subject = "Fix"
        let offered = Box(false)
        let outcome = try await composer.commit(push: true, prompts: RemotePrompts(offerForcePush: { _, _ in
            offered.value = true
            return false
        }))
        #expect(outcome == .pushCancelled(FakeGit.commit))
        #expect(offered.value)
        #expect(client.writes == [.commit(CommitRequest(message: "Fix\n")), .push(PushRequest(remote: "origin", branch: "main"))])
        await close(session)
    }

    // MARK: - ブランチ

    /// 切り替えと作成（作って切り替える）
    @Test func switchAndCreateBranch() async throws {
        let session = try await loadedSession()
        try await session.remote.switchBranch("topic")
        try await session.remote.createBranch("feature/x")
        #expect(client.writes == [.switchBranch("topic"), .createBranch("feature/x", switchingTo: true)])
        await close(session)
    }

    /// ブランチの切り替え・作成の最中は、コミットとほかのコマンドを実行できない（コミットが切り替えの後ろに並んで、別のブランチに入らないように）
    @Test func branchChangeBlocksCommitAndOtherCommands() async throws {
        let session = try await loadedSession()
        let remote = session.remote
        let composer = CommitComposer(repository: session.repository, remote: remote)
        composer.subject = "Fix"
        #expect(composer.blocker != .unavailable)

        for change in [{ try await remote.switchBranch("topic") }, { try await remote.createBranch("feature/x") }] as [@MainActor () async throws -> Void] {
            client.holdWrites()
            let count = client.writes.count
            let task = Task { try await change() }
            await client.waitForWrites(count + 1)
            #expect(remote.activity == .changingBranch)
            for command in SourceControlCommand.allCases {
                #expect(remote.blocker(for: command) == .busy)
            }
            #expect(composer.blocker == .unavailable)
            #expect(!composer.canAmend)
            await #expect(throws: RemoteOperationError.busy) { _ = try await remote.fetch() }

            client.releaseWrites()
            try await task.value
            #expect(remote.activity == .idle)
        }
        #expect(composer.blocker != .unavailable)
        await close(session)
    }

    /// 新しいブランチの名前: 空、不正、同じ名前がある
    @Test func validateNewBranchName() async throws {
        let session = try await loadedSession()
        client.setRefs([
            Ref(name: "refs/heads/main", target: Self.head, isHead: true),
            Ref(name: "refs/remotes/origin/topic", target: Self.head),
        ])
        #expect(try await session.remote.validateNewBranchName("  ") == .empty)
        #expect(try await session.remote.validateNewBranchName("-x") == .invalid)
        #expect(try await session.remote.validateNewBranchName("main") == .exists)
        #expect(try await session.remote.validateNewBranchName("topic") == nil)
        await close(session)
    }

    // MARK: - 進行中の操作（T49。仕様 GIT-09）

    private static func conflict(_ path: String) -> StatusEntry {
        .conflict(Conflict(path: RepoPath(path), kind: .bothModified, stageModes: [], worktreeMode: .regular, stageIDs: []))
    }

    private static func status(_ operation: InProgressOperation?, conflicts: Int) -> RepositoryStatus {
        var status = status()
        status.entries = (0..<conflicts).map { conflict("c\($0).txt") }
        status.inProgressOperation = operation
        return status
    }

    /// 様子は、進行中の操作と、解決していない競合の数。進行中の操作がなければ nil
    @Test func inProgressOperationStatus() async throws {
        let session = try await loadedSession(Self.status(.rebase, conflicts: 2))
        #expect(session.remote.inProgressOperation == InProgressOperationStatus(operation: .rebase, conflictCount: 2))

        await reload(session, to: Self.status(nil, conflicts: 0))
        #expect(session.remote.inProgressOperation == nil)
        await close(session)
    }

    /// 読み込み済みでない、進行中の操作がないときは、どの指示も出せない
    @Test func controlNeedsOperationInProgress() async throws {
        let unloaded = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        for action in OperationAction.allCases {
            #expect(unloaded.remote.blocker(for: action) == .unavailable)
        }
        await close(unloaded)

        let session = try await loadedSession(Self.status(nil, conflicts: 0))
        for action in OperationAction.allCases {
            #expect(session.remote.blocker(for: action) == .unavailable)
            await #expect(throws: RepositoryError.self) { try await session.remote.control(action) }
        }
        #expect(client.writes.isEmpty)
        await close(session)
    }

    /// 競合が残っていると続行できない（中止とスキップはできる）。マージは中止だけ（続行はコミットで行う。K12）
    @Test func controlBlockers() async throws {
        let session = try await loadedSession(Self.status(.rebase, conflicts: 1))
        let remote = session.remote
        #expect(remote.blocker(for: .continue) == .unresolvedConflicts)
        #expect(remote.blocker(for: .abort) == nil)
        #expect(remote.blocker(for: .skip) == nil)

        await reload(session, to: Self.status(.cherryPick, conflicts: 0))
        #expect(remote.blocker(for: .continue) == nil)

        await reload(session, to: Self.status(.merge, conflicts: 0))
        #expect(remote.blocker(for: .continue) == .unavailable)
        #expect(remote.blocker(for: .skip) == .unavailable)
        #expect(remote.blocker(for: .abort) == nil)
        await close(session)
    }

    /// 指示は、いまの進行中の操作に渡す。競合で続行できないときは git を呼ばない
    @Test func controlPassesCurrentOperation() async throws {
        let session = try await loadedSession(Self.status(.revert, conflicts: 1))
        await #expect(throws: RepositoryError.self) { try await session.remote.control(.continue) }
        #expect(client.writes.isEmpty)

        #expect(try await session.remote.control(.skip) == .finished)
        await reload(session, to: Self.status(.merge, conflicts: 1))
        try await session.remote.control(.abort)
        // 中止の前に pre-reset を記録する（計画 3 の M5）
        #expect(client.writes == [.control(.revert, .skip), .record(.preReset), .control(.merge, .abort)])
        #expect(session.remote.activity == .idle)
        await close(session)
    }

    /// pre-reset の記録に失敗したら、中止しない（仕様 RV-01）
    @Test func abortIsNotRunWhenTheSnapshotFails() async throws {
        let session = try await loadedSession(Self.status(.rebase, conflicts: 1))
        client.setRecordFailure(FakeGitError(name: "record"))
        await #expect(throws: FakeGitError(name: "record")) { try await session.remote.control(.abort) }
        #expect(client.writes == [.record(.preReset)])
        #expect(session.remote.activity == .idle)
        // 続行とスキップは記録しない
        client.setRecordFailure(nil)
        try await session.remote.control(.skip)
        #expect(client.writes == [.record(.preReset), .control(.rebase, .skip)])
        await close(session)
    }

    /// 続行が次のコミットで止まったとき、新しい状態を読み終えるまで最中のままにする。
    /// 古い状態（競合なし）のままスキップなどを許さない
    @Test func controlStaysBusyUntilStatusIsReloaded() async throws {
        let session = try await loadedSession(Self.status(.rebase, conflicts: 0))
        let remote = session.remote
        let stopped = Self.status(.rebase, conflicts: 1)
        client.setStatus(stopped)
        let reads = client.statusCount
        client.hold()

        let task = Task { try await remote.control(.continue) }
        await client.waitForStatusCalls(reads + 1)
        #expect(remote.activity == .controllingOperation(.continue))
        #expect(remote.blocker(for: .skip) == .busy)

        client.release(call: reads + 1)
        _ = try await task.value
        #expect(remote.activity == .idle)
        #expect(remote.inProgressOperation == InProgressOperationStatus(operation: .rebase, conflictCount: 1))
        #expect(remote.blocker(for: .continue) == .unresolvedConflicts)
        await close(session)
    }

    /// 続行・中止・スキップの最中は、コミットとほかのコマンドと、次の指示を実行できない
    @Test func controlBlocksCommitAndOtherCommands() async throws {
        let session = try await loadedSession(Self.status(.rebase, conflicts: 0))
        let remote = session.remote
        let composer = CommitComposer(repository: session.repository, remote: remote)
        composer.subject = "Fix"

        client.holdWrites()
        let task = Task { try await remote.control(.continue) }
        await client.waitForWrites(1)
        #expect(remote.activity == .controllingOperation(.continue))
        for command in SourceControlCommand.allCases {
            #expect(remote.blocker(for: command) == .busy)
        }
        for action in OperationAction.allCases {
            #expect(remote.blocker(for: action) == .busy)
        }
        await #expect(throws: RemoteOperationError.busy) { try await remote.control(.abort) }
        #expect(composer.blocker == .unavailable)

        client.releaseWrites()
        _ = try await task.value
        #expect(remote.activity == .idle)
        #expect(client.writes == [.control(.rebase, .continue)])
        await close(session)
    }
}

/// ブランチピッカーの中身（T48。仕様 GIT-05）
struct BranchMenuTests {
    private static let commit = ObjectID(hex: String(repeating: "1", count: 40))!

    private static func ref(_ name: String, symbolic: String? = nil) -> Ref {
        Ref(name: name, target: commit, symbolicTarget: symbolic)
    }

    /// ローカルのブランチは名前順で、現在のブランチに印が付く
    @Test func localsAreSortedWithCurrentMarked() {
        let menu = BranchMenu.make(
            branch: BranchStatus(head: .branch("main"), commit: Self.commit),
            refs: [Self.ref("refs/heads/topic10"), Self.ref("refs/heads/main"), Self.ref("refs/heads/topic2")],
            remotes: ["origin"]
        )
        #expect(menu.locals == [
            .init(name: "main", isCurrent: true), .init(name: "topic2", isCurrent: false), .init(name: "topic10", isCurrent: false),
        ])
        #expect(!menu.isDetached)
        #expect(menu.detachedCommit == nil)
    }

    /// 見出しのブランチが一覧にまだなくても出す（最初のコミットの前など）
    @Test func currentBranchIsAlwaysListed() {
        let menu = BranchMenu.make(branch: BranchStatus(head: .branch("main"), commit: nil), refs: [], remotes: nil)
        #expect(menu.locals == [.init(name: "main", isCurrent: true)])
    }

    /// detached なら、印の付いたブランチはなく、コミットを持つ
    @Test func detachedHead() {
        let menu = BranchMenu.make(
            branch: BranchStatus(head: .detached, commit: Self.commit),
            refs: [Self.ref("refs/heads/main")],
            remotes: ["origin"]
        )
        #expect(menu.isDetached)
        #expect(menu.detachedCommit == Self.commit)
        #expect(menu.locals == [.init(name: "main", isCurrent: false)])
    }

    /// リモートのブランチは、ローカルにない名前で、1 つのリモートにだけあるもの。シンボリックな参照は出さない
    @Test func remoteBranches() {
        let menu = BranchMenu.make(
            branch: BranchStatus(head: .branch("main"), commit: Self.commit),
            refs: [
                Self.ref("refs/heads/main"),
                Self.ref("refs/remotes/origin/HEAD", symbolic: "refs/remotes/origin/main"),
                Self.ref("refs/remotes/origin/main"),
                Self.ref("refs/remotes/origin/feature/x"),
                Self.ref("refs/remotes/origin/shared"),
                Self.ref("refs/remotes/fork/shared"),
                Self.ref("refs/remotes/team/a/topic"),
            ],
            remotes: ["origin", "fork", "team/a"]
        )
        #expect(menu.remotes == [
            .init(displayName: "origin/feature/x", branchName: "feature/x"),
            .init(displayName: "team/a/topic", branchName: "topic"),
        ])
    }

    /// リモートの名前を読んでいなければ、最初の `/` で分ける
    @Test func remoteNamesUnknown() {
        let menu = BranchMenu.make(
            branch: BranchStatus(head: .branch("main"), commit: Self.commit),
            refs: [Self.ref("refs/remotes/origin/feature/x")],
            remotes: nil
        )
        #expect(menu.remotes == [.init(displayName: "origin/feature/x", branchName: "feature/x")])
    }
}

/// 問い合わせの閉包から書き込む入れ物
@MainActor
private final class Box<Value> {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
