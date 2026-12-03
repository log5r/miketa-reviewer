import Darwin
import Foundation
@testable import GitCLI
import GitKit
import ProcessKit
import Testing

/// fetch、pull、push（T39。設計書 5.1。仕様 GIT-06、GIT-07、GIT-08、NFR-12）。
///
/// リモートはどれも一時ディレクトリの bare リポジトリか、`core.sshCommand` の偽の ssh で、外へ通信しない。
struct GitRemoteOperatingTests {
    // MARK: - 手助け

    /// `root/remote.git` を `origin` にして main を上流つきで push し、`root/other` に別の作業コピーを作る
    private func setUpRemote(_ repository: TemporaryRepository) async throws -> URL {
        let remote = repository.root.appending(path: "remote.git", directoryHint: .isDirectory)
        try await repository.git(["init", "-q", "--bare", "-b", "main", remote.path(percentEncoded: false)], in: repository.root)
        try await repository.git(["remote", "add", "origin", remote.path(percentEncoded: false)])
        try await repository.git(["push", "-q", "-u", "origin", "main"])
        let other = repository.root.appending(path: "other", directoryHint: .isDirectory)
        try await repository.git(["clone", "-q", "-b", "main", remote.path(percentEncoded: false), other.path(percentEncoded: false)], in: repository.root)
        return other
    }

    private func commit(_ repository: TemporaryRepository, in folder: URL? = nil, _ file: String, _ contents: String) async throws {
        let directory = folder ?? repository.url
        try Data(contents.utf8).write(to: directory.appending(path: file))
        try await repository.git(["add", file], in: directory)
        try await repository.git(["commit", "-q", "-m", "\(file): \(contents)"], in: directory)
    }

    private func revision(_ repository: TemporaryRepository, _ name: String, in folder: URL? = nil) async throws -> String {
        try await repository.git(["rev-parse", name], in: folder).trimmingCharacters(in: .newlines)
    }

    private func collect(_ stream: AsyncThrowingStream<RemoteEvent, any Error>) async throws -> [RemoteEvent] {
        var events: [RemoteEvent] = []
        for try await event in stream {
            events.append(event)
        }
        return events
    }

    private func progress(_ events: [RemoteEvent]) -> [RemoteProgress] {
        events.compactMap { if case .progress(let progress) = $0 { progress } else { nil } }
    }

    private func remoteFailure(of error: (any Error)?) -> RemoteFailure? {
        guard case .remoteFailed(let failure, _)? = error as? GitError else { return nil }
        return failure
    }

    // MARK: - fetch

    /// 取ってきたコミットがリモート追跡ブランチに入り、behind が増える。進捗が届く
    @Test func fetchUpdatesRemoteTrackingBranches() async throws {
        try await TemporaryRepository.with { repository in
            let other = try await setUpRemote(repository)
            try await commit(repository, in: other, "a.txt", "from other")
            try await repository.git(["push", "-q"], in: other)
            let git = try #require(try await repository.open())

            let events = try await collect(git.fetch())

            #expect(try await revision(repository, "refs/remotes/origin/main") == (try await revision(repository, "HEAD", in: other)))
            #expect(try await git.status(includeIgnored: false).branch.aheadBehind == AheadBehind(ahead: 0, behind: 1))
            #expect(!progress(events).isEmpty)
            #expect(progress(events).contains { $0.fraction != nil })
            #expect(try await git.remotes() == ["origin"])
        }
    }

    // MARK: - pull

    @Test func pullFastForwards() async throws {
        try await TemporaryRepository.with { repository in
            let other = try await setUpRemote(repository)
            try await commit(repository, in: other, "a.txt", "from other")
            try await repository.git(["push", "-q"], in: other)
            let git = try #require(try await repository.open())

            let events = try await collect(git.pull())

            #expect(!events.contains { if case .stopped = $0 { true } else { false } })
            #expect(try await revision(repository, "HEAD") == (try await revision(repository, "HEAD", in: other)))
        }
    }

    /// 競合するとマージかリベースが進行中になり、`.stopped` を流して正常に終える（方式は git の設定に従う）
    @Test(arguments: [(false, InProgressOperation.merge), (true, InProgressOperation.rebase)])
    func conflictingPullStops(rebase: Bool, expected: InProgressOperation) async throws {
        try await TemporaryRepository.with { repository in
            let other = try await setUpRemote(repository)
            try await commit(repository, in: other, "f.txt", "theirs\n")
            try await repository.git(["push", "-q"], in: other)
            try await commit(repository, "f.txt", "ours\n")
            try await repository.git(["config", "pull.rebase", rebase ? "true" : "false"])
            let git = try #require(try await repository.open())

            let events = try await collect(git.pull())

            #expect(events.last == .stopped(expected))
            #expect(try await git.status(includeIgnored: false).inProgressOperation == expected)
        }
    }

    /// 分岐していて方式が設定されていなければ、git のエラーのまま投げる。進行中の操作は作らない
    @Test func divergentPullWithoutStrategyFails() async throws {
        try await TemporaryRepository.with { repository in
            let other = try await setUpRemote(repository)
            try await commit(repository, in: other, "a.txt", "theirs\n")
            try await repository.git(["push", "-q"], in: other)
            try await commit(repository, "b.txt", "ours\n")
            let git = try #require(try await repository.open())

            let error = await #expect(throws: GitError.self) {
                _ = try await collect(git.pull())
            }

            guard case .commandFailed(let record)? = error else {
                Issue.record("unexpected error: \(String(describing: error))")
                return
            }
            #expect(record.standardErrorText.contains("divergent"))
            #expect(try await git.status(includeIgnored: false).inProgressOperation == nil)
        }
    }

    // MARK: - push

    /// 上流のないブランチを push し、上流を設定する。進捗が届く
    @Test func pushingNewBranchSetsUpstream() async throws {
        try await TemporaryRepository.with { repository in
            _ = try await setUpRemote(repository)
            try await repository.git(["switch", "-q", "-c", "feature/日本語"])
            try await commit(repository, "a.txt", "feature\n")
            let git = try #require(try await repository.open())

            let events = try await collect(git.push(PushRequest(remote: "origin", branch: "feature/日本語", setsUpstream: true)))

            #expect(try await revision(repository, "refs/remotes/origin/feature/日本語") == (try await revision(repository, "HEAD")))
            let branch = try await git.status(includeIgnored: false).branch
            #expect(branch.upstream == "origin/feature/日本語")
            #expect(branch.aheadBehind == AheadBehind(ahead: 0, behind: 0))
            #expect(!progress(events).isEmpty)
        }
    }

    /// 別の名前のリモートのブランチへ push する。上流は変えない
    @Test func pushesToDifferentRemoteBranch() async throws {
        try await TemporaryRepository.with { repository in
            _ = try await setUpRemote(repository)
            let git = try #require(try await repository.open())

            _ = try await collect(git.push(PushRequest(remote: "origin", branch: "main", remoteBranch: "copy")))

            #expect(try await revision(repository, "refs/remotes/origin/copy") == (try await revision(repository, "HEAD")))
            #expect(try await git.status(includeIgnored: false).branch.upstream == "origin/main")
        }
    }

    /// リモートが先に進んでいれば拒否され、`.nonFastForward` に分類する（fetch の前と後のどちらも）
    @Test func rejectedPushIsClassified() async throws {
        try await TemporaryRepository.with { repository in
            let other = try await setUpRemote(repository)
            try await commit(repository, in: other, "a.txt", "theirs\n")
            try await repository.git(["push", "-q"], in: other)
            try await commit(repository, "b.txt", "ours\n")
            let git = try #require(try await repository.open())
            let request = PushRequest(remote: "origin", branch: "main")

            // fetch の前は「fetch first」
            let first = await #expect(throws: GitError.self) {
                _ = try await collect(git.push(request))
            }
            #expect(remoteFailure(of: first) == .pushRejected(.nonFastForward))

            // fetch の後は「non-fast-forward」
            _ = try await collect(git.fetch())
            let second = await #expect(throws: GitError.self) {
                _ = try await collect(git.push(request))
            }
            #expect(remoteFailure(of: second) == .pushRejected(.nonFastForward))
        }
    }

    /// force-with-lease は、リモートのブランチが期待どおりなら置き換え、違えば `.staleLease` で断る
    @Test func forceWithLease() async throws {
        try await TemporaryRepository.with { repository in
            let other = try await setUpRemote(repository)
            let original = try await revision(repository, "HEAD")
            try await commit(repository, "b.txt", "ours\n")
            let ours = try await revision(repository, "HEAD")
            try await commit(repository, in: other, "a.txt", "theirs\n")
            try await repository.git(["push", "-q"], in: other)
            let theirs = try await revision(repository, "HEAD", in: other)
            let git = try #require(try await repository.open())

            // 期待（最初のコミット）とリモート（other のコミット）が違う
            let stale = await #expect(throws: GitError.self) {
                _ = try await collect(git.push(PushRequest(
                    remote: "origin", branch: "main", force: .withLease(expected: ObjectID(hex: original))
                )))
            }
            #expect(remoteFailure(of: stale) == .pushRejected(.staleLease))
            #expect(try await revision(repository, "main", in: repository.root.appending(path: "remote.git")) == theirs)

            // 期待がリモートと同じなら置き換える
            _ = try await collect(git.push(PushRequest(
                remote: "origin", branch: "main", force: .withLease(expected: ObjectID(hex: theirs))
            )))
            #expect(try await revision(repository, "main", in: repository.root.appending(path: "remote.git")) == ours)

            // 期待が nil（ブランチがない）なら、ないときだけ作る。あれば（別のコミットで置き換えようとすると）断る
            _ = try await collect(git.push(PushRequest(
                remote: "origin", branch: "main", remoteBranch: "fresh", force: .withLease(expected: nil)
            )))
            try await commit(repository, "c.txt", "next\n")
            let again = await #expect(throws: GitError.self) {
                _ = try await collect(git.push(PushRequest(
                    remote: "origin", branch: "main", remoteBranch: "fresh", force: .withLease(expected: nil)
                )))
            }
            #expect(remoteFailure(of: again) == .pushRejected(.staleLease))
        }
    }

    /// 不正なブランチの名前は、git の push を呼ばずに断る（`-` で始まる名前がオプションとして読まれない）
    @Test func pushRejectsInvalidBranchNames() async throws {
        try await TemporaryRepository.with { repository in
            _ = try await setUpRemote(repository)
            let git = try #require(try await repository.open())

            await #expect(throws: GitBranchError.invalidName("--delete")) {
                _ = try await collect(git.push(PushRequest(remote: "origin", branch: "--delete")))
            }
            await #expect(throws: GitBranchError.invalidName("a..b")) {
                _ = try await collect(git.push(PushRequest(remote: "origin", branch: "main", remoteBranch: "a..b")))
            }
            // `-` で始まるリモートの名前は、`--end-of-options` の後なのでリモートとして読まれ、失敗する
            await #expect(throws: GitError.self) {
                _ = try await collect(git.push(PushRequest(remote: "--mirror", branch: "main")))
            }
            #expect(try await repository.git(["ls-remote", "--heads", "origin"]).split(separator: "\n").count == 1)
        }
    }

    // MARK: - 認証（仕様 GIT-07）

    /// 偽の ssh（`core.sshCommand`）の失敗を分類する。端末で尋ねない
    @Test(arguments: [
        ("Permission denied (publickey).", AuthenticationFailure.sshKey),
        ("Host key verification failed.", AuthenticationFailure.hostKey),
    ])
    func sshFailuresAreClassified(message: String, expected: AuthenticationFailure) async throws {
        try await TemporaryRepository.with { repository in
            let ssh = try repository.writeExecutable("fake-ssh", "#!/bin/sh\necho 'git@example.invalid: \(message)' >&2\nexit 255\n")
            try await repository.git(["config", "core.sshCommand", ssh.path(percentEncoded: false)])
            try await repository.git(["remote", "add", "origin", "ssh://git@example.invalid/repo.git"])
            let git = try #require(try await repository.open())

            for stream in [git.fetch(), git.push(PushRequest(remote: "origin", branch: "main"))] {
                let error = await #expect(throws: GitError.self) {
                    _ = try await collect(stream)
                }
                #expect(remoteFailure(of: error) == .authentication(expected))
            }
        }
    }

    // MARK: - キャンセル（仕様 GIT-08）

    /// ストリームの消費をやめると、git と、git が起こしたプロセス（upload-pack）が終わる
    @Test func cancellingStopsProcessGroup() async throws {
        try await TemporaryRepository.with { repository in
            _ = try await setUpRemote(repository)
            let pidFile = repository.root.appending(path: "upload-pack.pid")
            let uploadPack = try repository.writeExecutable(
                "slow-upload-pack",
                "#!/bin/sh\necho $$ > '\(pidFile.path(percentEncoded: false))'\nexec sleep 60\n"
            )
            try await repository.git(["config", "remote.origin.uploadpack", uploadPack.path(percentEncoded: false)])
            let git = try #require(try await repository.open())

            let consumer = Task { try await collect(git.fetch()) }
            var pid: pid_t?
            for _ in 0..<200 where pid == nil {
                try await Task.sleep(for: .milliseconds(25))
                pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            let started = try #require(pid)
            #expect(kill(started, 0) == 0)

            // 消費する側がキャンセルすると、ストリームは（エラーでなく）そこで終わる
            consumer.cancel()
            _ = await consumer.result

            var alive = true
            for _ in 0..<200 where alive {
                alive = kill(started, 0) == 0
                if alive { try await Task.sleep(for: .milliseconds(25)) }
            }
            #expect(!alive)
        }
    }

    // MARK: - 分類と進捗の読み取り

    @Test func classifiesFailureMessages() {
        func record(standardError: String, standardOutput: String = "") -> CommandRecord {
            CommandRecord(
                startedAt: Date(),
                duration: .zero,
                executable: URL(filePath: "/usr/bin/git"),
                arguments: [],
                workingDirectory: URL(filePath: "/"),
                status: .exited(128),
                standardOutputTail: Data(standardOutput.utf8),
                standardErrorTail: Data(standardError.utf8),
                isStandardOutputTruncated: false,
                isStandardErrorTruncated: false,
                origin: .user
            )
        }
        let cases: [(String, String, Bool, RemoteFailure?)] = [
            ("fatal: could not read Username for 'https://example.invalid': terminal prompts disabled\n", "", false, .authentication(.httpsCredentials)),
            ("remote: Invalid username or password.\nfatal: Authentication failed for 'https://example.invalid/x.git/'\n", "", false, .authentication(.httpsCredentials)),
            ("git@example.invalid: Permission denied (publickey).\nfatal: Could not read from remote repository.\n", "", false, .authentication(.sshKey)),
            ("Received disconnect: Too many authentication failures\n", "", false, .authentication(.sshKey)),
            ("@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@\nPermission denied (publickey).\nHost key verification failed.\n", "", false, .authentication(.hostKey)),
            ("No ED25519 host key is known for example.invalid and you have requested strict checking.\n", "", false, .authentication(.hostKey)),
            ("error: failed to push some refs\n", "!\trefs/heads/main:refs/heads/main\t[rejected] (fetch first)\nDone\n", true, .pushRejected(.nonFastForward)),
            ("error: failed to push some refs\n", "!\trefs/heads/main:refs/heads/main\t[rejected] (non-fast-forward)\nDone\n", true, .pushRejected(.nonFastForward)),
            ("error: failed to push some refs\n", "!\trefs/heads/main:refs/heads/main\t[rejected] (stale info)\nDone\n", true, .pushRejected(.staleLease)),
            // push でなければ拒否の文言を見ない
            ("", "[rejected] (non-fast-forward)\n", false, nil),
            ("fatal: repository 'x' does not exist\n", "", true, nil),
        ]
        for (standardError, standardOutput, isPush, expected) in cases {
            #expect(
                GitRepository.classify(record(standardError: standardError, standardOutput: standardOutput), isPush: isPush) == expected,
                "\(standardError)\(standardOutput)"
            )
        }
    }
}
