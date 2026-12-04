import Foundation
import GitKit
import Testing
import WorkspaceKit

/// コミットのメッセージの組み立てと分け方（T47。設計 2.3 の「コミットの入力欄」。仕様 GIT-04）
struct CommitMessageTests {
    /// 件名と本文を空行で区切り、前後の余分な空白と空行を除き、末尾に改行を 1 つ付ける
    @Test(arguments: [
        ("Fix the bug", "", "Fix the bug\n"),
        ("  Fix the bug \n", "  \n", "Fix the bug\n"),
        ("Fix the bug", "Details.", "Fix the bug\n\nDetails.\n"),
        ("Fix the bug", "\n\n  indented\nsecond line  \n\n", "Fix the bug\n\n  indented\nsecond line\n"),
        ("修正する", "日本語の本文。\n\n2 段落目。", "修正する\n\n日本語の本文。\n\n2 段落目。\n"),
    ])
    func compose(subject: String, body: String, expected: String) {
        #expect(CommitMessage.compose(subject: subject, body: body) == expected)
    }

    /// 最初の行が件名、その後の空行を除いた残りが本文。末尾の空白は除く
    @Test(arguments: [
        ("Subject\n", "Subject", ""),
        ("Subject\n\nBody line 1\nBody line 2\n\n", "Subject", "Body line 1\nBody line 2"),
        ("\n\nSubject  \nNo blank line\n", "Subject", "No blank line"),
        ("Merge branch 'topic'\n\n  indented\n", "Merge branch 'topic'", "  indented"),
        ("", "", ""),
    ])
    func split(message: String, subject: String, body: String) {
        let parts = CommitMessage.split(message)
        #expect(parts.subject == subject)
        #expect(parts.body == body)
    }

    /// 分けてつなぎ直すと、件名の後に空行のあるメッセージは元に戻る
    @Test func splitAndComposeRoundTrip() {
        let message = "Subject\n\nParagraph 1.\n\nParagraph 2.\n"
        let parts = CommitMessage.split(message)
        #expect(CommitMessage.compose(subject: parts.subject, body: parts.body) == message)
    }
}

/// コミットしてプッシュのプッシュ先（T47。計画 2 の K11。仕様 GIT-06）
struct PushDestinationTests {
    private static let commit = ObjectID(hex: String(repeating: "1", count: 40))!

    private static func branch(_ name: String?, upstream: String? = nil) -> BranchStatus {
        BranchStatus(head: name.map { .branch($0) } ?? .detached, commit: commit, upstream: upstream)
    }

    /// 上流があれば、そのリモートとブランチへ。リモートの名前は最も長く一致するもの
    @Test func upstreamIsUsed() {
        #expect(PushDestination.resolve(branch: Self.branch("main", upstream: "origin/main"), remotes: ["origin", "fork"])
            == .request(PushRequest(remote: "origin", branch: "main")))
        #expect(PushDestination.resolve(branch: Self.branch("topic", upstream: "fork/feature/x"), remotes: ["origin", "fork"])
            == .request(PushRequest(remote: "fork", branch: "topic", remoteBranch: "feature/x")))
        #expect(PushDestination.resolve(branch: Self.branch("main", upstream: "team/a/main"), remotes: ["team", "team/a"])
            == .request(PushRequest(remote: "team/a", branch: "main")))
    }

    /// 上流がない、または上流のリモートが一覧にないときは、K11 の既定のリモートに上流を設定してプッシュする
    @Test func defaultRemoteSetsUpstream() {
        #expect(PushDestination.resolve(branch: Self.branch("main"), remotes: ["upstream"])
            == .request(PushRequest(remote: "upstream", branch: "main", setsUpstream: true)))
        #expect(PushDestination.resolve(branch: Self.branch("main"), remotes: ["fork", "origin"])
            == .request(PushRequest(remote: "origin", branch: "main", setsUpstream: true)))
        #expect(PushDestination.resolve(branch: Self.branch("main", upstream: "gone/main"), remotes: ["origin"])
            == .request(PushRequest(remote: "origin", branch: "main", setsUpstream: true)))
    }

    /// 既定のリモートを決められなければ選ばせる。リモートがない、detached HEAD はプッシュできない
    @Test func otherCases() {
        #expect(PushDestination.resolve(branch: Self.branch("main"), remotes: ["a", "b"]) == .chooseRemote(["a", "b"]))
        #expect(PushDestination.resolve(branch: Self.branch("main"), remotes: []) == .noRemote)
        #expect(PushDestination.resolve(branch: Self.branch(nil, upstream: "origin/main"), remotes: ["origin"]) == .detachedHead)
    }
}

/// コミットの入力欄のモデル（T47。設計 2.3 の「コミットの入力欄」。仕様 GIT-04、計画 2 の K12）。
///
/// 偽のホストと偽の `GitClient` で確かめる
@MainActor
struct CommitComposerTests {
    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!
    private static let head = ObjectID(hex: String(repeating: "1", count: 40))!

    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
    private let host = FakeWorkspaceHost(fileContents: FakeFileContents())
    private let clock = ManualClock()

    private var client: FakeGitClient { host.git.client }

    private static func status(
        staged: Bool = true, conflict: Bool = false, operation: InProgressOperation? = nil,
        commit: ObjectID? = head, upstream: String? = nil
    ) -> RepositoryStatus {
        var entries: [StatusEntry] = [.tracked(TrackedChange(
            path: RepoPath("a.txt"), staged: staged ? .modified : nil, unstaged: staged ? nil : .modified,
            headMode: .regular, indexMode: .regular, worktreeMode: .regular, headID: zero, indexID: zero
        ))]
        if conflict {
            entries.append(.conflict(Conflict(
                path: RepoPath("c.txt"), kind: .bothModified, stageModes: [.regular, .regular, .regular],
                worktreeMode: .regular, stageIDs: [zero, zero, zero]
            )))
        }
        return RepositoryStatus(
            branch: BranchStatus(head: .branch("main"), commit: commit, upstream: upstream),
            entries: entries, inProgressOperation: operation
        )
    }

    /// 状態を `status` にして読み込んだセッションを作る
    private func loadedSession(_ status: RepositoryStatus = status()) async throws -> WorkspaceSession {
        host.git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        client.setStatus(status)
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        try await session.decideTrust(.trusted)
        await waitUntil { if case .loaded = session.repository.state { true } else { false } }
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

    // MARK: - コミットの可否

    /// 件名が空、ステージしたものがない、競合が残っているときはコミットできない
    @Test func blockers() async throws {
        let session = try await loadedSession(Self.status(staged: false))
        let composer = CommitComposer(repository: session.repository)

        #expect(composer.blocker == .emptySubject)
        composer.subject = "  \n"
        #expect(composer.blocker == .emptySubject)
        composer.subject = "Fix"
        #expect(composer.blocker == .nothingStaged)

        await reload(session, to: Self.status(staged: true))
        #expect(composer.blocker == nil)

        await reload(session, to: Self.status(staged: true, conflict: true))
        #expect(composer.blocker == .unresolvedConflicts)
        await close(session)
    }

    /// amend とマージの続行は、ステージしたものがなくてもコミットできる
    @Test func amendAndMergeDoNotNeedStagedChanges() async throws {
        let session = try await loadedSession(Self.status(staged: false))
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Reword"
        #expect(composer.blocker == .nothingStaged)

        try await composer.setAmend(true)
        #expect(composer.blocker == nil)
        try await composer.setAmend(false)

        await reload(session, to: Self.status(staged: false, operation: .merge))
        #expect(composer.blocker == nil)
        await close(session)
    }

    /// 読み込み済みでなければコミットできず、amend も選べない
    @Test func unavailableWithoutRepository() async throws {
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"
        #expect(composer.blocker == .unavailable)
        #expect(!composer.canAmend)
        await #expect(throws: RepositoryError.notAvailable) { _ = try await composer.commit(push: false) }
        #expect(client.writes.isEmpty)
    }

    // MARK: - amend

    /// amend を入れると、欄が空なら HEAD のメッセージが入る。外すと、そのままなら空に戻る
    @Test func amendLoadsHeadMessage() async throws {
        let session = try await loadedSession()
        client.setMessages(head: "Old subject\n\nOld body\n", merge: nil)
        let composer = CommitComposer(repository: session.repository)
        #expect(composer.canAmend)

        try await composer.setAmend(true)
        #expect(composer.amend)
        #expect(composer.subject == "Old subject")
        #expect(composer.body == "Old body")

        try await composer.setAmend(false)
        #expect(!composer.amend)
        #expect(composer.subject.isEmpty)
        #expect(composer.body.isEmpty)
        await close(session)
    }

    /// 書いてあるメッセージは amend で置き換えない。入れたメッセージを直した後に外しても残す
    @Test func amendKeepsTypedMessage() async throws {
        let session = try await loadedSession()
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Typed"
        try await composer.setAmend(true)
        #expect(composer.subject == "Typed")
        try await composer.setAmend(false)
        #expect(composer.subject == "Typed")

        composer.subject = ""
        try await composer.setAmend(true)
        #expect(composer.subject == "head message")
        composer.body = "Edited"
        try await composer.setAmend(false)
        #expect(composer.subject == "head message")
        #expect(composer.body == "Edited")
        await close(session)
    }

    /// 最初のコミットの前は amend を選べない
    @Test func amendNeedsHeadCommit() async throws {
        let session = try await loadedSession(Self.status(commit: nil))
        let composer = CommitComposer(repository: session.repository)
        #expect(!composer.canAmend)
        await #expect(throws: RepositoryError.notAvailable) { try await composer.setAmend(true) }
        #expect(!composer.amend)
        await close(session)
    }

    // MARK: - マージの続行（K12）

    /// マージが進行中になり、欄が空なら、マージのメッセージが入る。1 回のマージで 1 回だけ
    @Test func mergeMessageIsPrefilledOnce() async throws {
        let session = try await loadedSession()
        client.setMessages(head: nil, merge: "Merge branch 'topic'")
        let composer = CommitComposer(repository: session.repository)

        await composer.repositoryDidChange()
        #expect(composer.subject.isEmpty)

        await reload(session, to: Self.status(operation: .merge))
        await composer.repositoryDidChange()
        #expect(composer.subject == "Merge branch 'topic'")

        // 消した後に、同じマージの間はまた入れない
        composer.subject = ""
        await composer.repositoryDidChange()
        #expect(composer.subject.isEmpty)

        // マージが終われば、次のマージでまた入れる
        await reload(session, to: Self.status())
        await composer.repositoryDidChange()
        await reload(session, to: Self.status(operation: .merge))
        await composer.repositoryDidChange()
        #expect(composer.subject == "Merge branch 'topic'")
        await close(session)
    }

    /// 書いてあるメッセージはマージのメッセージで置き換えない
    @Test func mergeMessageKeepsTypedMessage() async throws {
        let session = try await loadedSession(Self.status(operation: .merge))
        client.setMessages(head: nil, merge: "Merge branch 'topic'")
        let composer = CommitComposer(repository: session.repository)
        composer.body = "typed"
        await composer.repositoryDidChange()
        #expect(composer.subject.isEmpty)
        #expect(composer.body == "typed")
        await close(session)
    }

    // MARK: - コミット

    /// 件名と本文、amend、sign-off をそのまま渡し、成功したら欄を空にして amend を外す。sign-off は残す
    @Test func commitSendsRequestAndClears() async throws {
        let session = try await loadedSession()
        let composer = CommitComposer(repository: session.repository)
        try await composer.setAmend(true)
        composer.subject = "Fix the bug"
        composer.body = "Details."
        composer.signOff = true

        #expect(try await composer.commit(push: false) == .committed(FakeGit.commit))

        #expect(client.writes == [.commit(CommitRequest(message: "Fix the bug\n\nDetails.\n", amend: true, signOff: true))])
        #expect(composer.subject.isEmpty)
        #expect(composer.body.isEmpty)
        #expect(!composer.amend)
        #expect(composer.signOff)
        #expect(composer.activity == .idle)
        await close(session)
    }

    /// コミットに失敗したら欄を残し、プッシュしない
    @Test func failedCommitKeepsMessageAndDoesNotPush() async throws {
        let session = try await loadedSession(Self.status(upstream: "origin/main"))
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"
        client.setWriteFailure(FakeGitError(name: "pre-commit"))

        await #expect(throws: FakeGitError(name: "pre-commit")) { _ = try await composer.commit(push: true) }

        #expect(client.writes == [.commit(CommitRequest(message: "Fix\n"))])
        #expect(composer.subject == "Fix")
        #expect(composer.activity == .idle)
        await close(session)
    }

    /// コミットしてプッシュは、コミットが成功した後に上流へプッシュする
    @Test func commitAndPushPushesAfterCommit() async throws {
        let session = try await loadedSession(Self.status(upstream: "origin/main"))
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"

        #expect(try await composer.commit(push: true) == .pushed(FakeGit.commit))

        #expect(client.writes == [.commit(CommitRequest(message: "Fix\n")), .push(PushRequest(remote: "origin", branch: "main"))])
        #expect(composer.activity == .idle)
        await close(session)
    }

    /// 上流がなく既定のリモートを決められなければ、コミットの前に選ばせる。キャンセルしたら何もしない
    @Test func commitAndPushAsksForRemote() async throws {
        let session = try await loadedSession()
        client.setRemotes(["a", "b"])
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"

        #expect(try await composer.commit(push: true) { _ in nil } == .cancelled)
        #expect(client.writes.isEmpty)
        #expect(composer.subject == "Fix")

        var offered: [String] = []
        let outcome = try await composer.commit(push: true) { remotes in
            offered = remotes
            return "b"
        }
        #expect(outcome == .pushed(FakeGit.commit))
        #expect(offered == ["a", "b"])
        #expect(client.writes == [.commit(CommitRequest(message: "Fix\n")), .push(PushRequest(remote: "b", branch: "main", setsUpstream: true))])
        await close(session)
    }

    /// リモートがなければ、コミットせずに理由を投げる
    @Test func commitAndPushWithoutRemoteDoesNotCommit() async throws {
        let session = try await loadedSession()
        client.setRemotes([])
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"

        await #expect {
            _ = try await composer.commit(push: true)
        } throws: { error in
            if case CommitError.cannotPush(.noRemote) = error { true } else { false }
        }
        #expect(client.writes.isEmpty)
        #expect(composer.subject == "Fix")
        await close(session)
    }

    /// プッシュの失敗は、コミットしたことを添えて投げる。欄は空になっている
    @Test func pushFailureKeepsCommit() async throws {
        let session = try await loadedSession(Self.status(upstream: "origin/main"))
        client.setPushFailure(FakeGitError(name: "rejected"))
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"

        await #expect {
            _ = try await composer.commit(push: true)
        } throws: { error in
            guard case CommitError.pushFailed(let commit, let underlying) = error else { return false }
            return commit == FakeGit.commit && underlying as? FakeGitError == FakeGitError(name: "rejected")
        }
        #expect(composer.subject.isEmpty)
        #expect(composer.activity == .idle)
        await close(session)
    }

    /// プッシュの途中は進捗が届き、コミットできない。キャンセルするとプッシュを止めて、コミットは残る
    @Test func cancellingPushKeepsCommit() async throws {
        let session = try await loadedSession(Self.status(upstream: "origin/main"))
        client.holdPush()
        let composer = CommitComposer(repository: session.repository)
        composer.subject = "Fix"

        let task = Task { try await composer.commit(push: true) }
        await waitUntil { if case .pushing(.some) = composer.activity { true } else { false } }
        #expect(composer.activity == .pushing(RemoteProgress(parsing: FakeGitClient.progressLine)))
        #expect(composer.blocker == .unavailable)
        #expect(!composer.canAmend)

        task.cancel()
        #expect(try await task.value == .pushCancelled(FakeGit.commit))
        await waitUntil { client.remoteTerminations == 1 }
        #expect(composer.activity == .idle)
        client.releasePush()
        await close(session)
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
