import Foundation
@testable import GitCLI
import GitKit
import Testing

/// ブランチの一覧、切り替え、作成（T38。設計書 5.1。仕様 GIT-05）
struct GitBranchingTests {
    // MARK: - 手助け

    /// 一時ディレクトリの bare リポジトリを `origin` にし、main を上流つきで push する
    private func addRemote(_ repository: TemporaryRepository) async throws {
        let remote = repository.root.appending(path: "remote.git", directoryHint: .isDirectory)
        try await repository.git(["init", "-q", "--bare", remote.path(percentEncoded: false)], in: repository.root)
        try await repository.git(["remote", "add", "origin", remote.path(percentEncoded: false)])
        try await repository.git(["push", "-q", "-u", "origin", "main"])
    }

    private func commit(_ repository: TemporaryRepository, _ file: String, _ message: String) async throws {
        try repository.write(file, message + "\n")
        try await repository.git(["add", file])
        try await repository.git(["commit", "-q", "-m", message])
    }

    private func currentBranch(_ repository: TemporaryRepository) async throws -> String {
        try await repository.git(["branch", "--show-current"]).trimmingCharacters(in: .newlines)
    }

    // MARK: - 一覧

    /// 現在のブランチ、上流、ahead/behind、上流が消えたブランチ、リモートのブランチ
    @Test func listsBranchesWithTracking() async throws {
        try await TemporaryRepository.with { repository in
            try await addRemote(repository)
            // main: 1 つ進めて push した後、1 つ戻して別のコミットを作る（ahead 1、behind 1）
            try await commit(repository, "a.txt", "pushed")
            try await repository.git(["push", "-q"])
            try await repository.git(["reset", "-q", "--hard", "HEAD~1"])
            try await commit(repository, "b.txt", "local")
            // in-sync: 上流と同じ
            try await repository.git(["branch", "synced"])
            try await repository.git(["push", "-q", "-u", "origin", "synced"])
            // gone: 上流を消したブランチ
            try await repository.git(["branch", "old"])
            try await repository.git(["push", "-q", "-u", "origin", "old"])
            try await repository.git(["push", "-q", "origin", "--delete", "old"])
            // 上流のないブランチ
            try await repository.git(["branch", "local-only"])
            let git = try #require(try await repository.open())

            let refs = try await git.branches()
            let byName = Dictionary(uniqueKeysWithValues: refs.map { ($0.name, $0) })

            let main = try #require(byName["refs/heads/main"])
            #expect(main.isHead)
            #expect(main.upstream == "refs/remotes/origin/main")
            #expect(main.tracking == .diverged(ahead: 1, behind: 1))
            #expect(byName["refs/heads/synced"]?.tracking == .inSync)
            #expect(byName["refs/heads/old"]?.tracking == .gone)
            #expect(byName["refs/heads/local-only"]?.upstream == nil)
            #expect(byName["refs/heads/local-only"]?.tracking == nil)
            #expect(byName["refs/remotes/origin/main"] != nil)
            #expect(byName["refs/remotes/origin/synced"] != nil)
            #expect(byName["refs/remotes/origin/old"] == nil)
            #expect(refs.filter(\.isHead).count == 1)
            // タグは入らない
            try await repository.git(["tag", "v1"])
            #expect(try await git.branches().allSatisfy { !$0.name.hasPrefix("refs/tags/") })
        }
    }

    /// detached HEAD では、どのブランチも現在のブランチでない。ブランチへ切り替えて戻れる
    @Test func detachedHead() async throws {
        try await TemporaryRepository.with { repository in
            try await commit(repository, "a.txt", "second")
            try await repository.git(["checkout", "-q", "--detach", "HEAD~1"])
            let git = try #require(try await repository.open())

            #expect(try await git.branches().allSatisfy { !$0.isHead })
            #expect(try await git.status(includeIgnored: false).branch.head == .detached)

            try await git.switchBranch("main")
            #expect(try await currentBranch(repository) == "main")
        }
    }

    // MARK: - 切り替えと作成

    @Test func switchesBranches() async throws {
        try await TemporaryRepository.with { repository in
            try await repository.git(["branch", "feature/日本語"])
            let git = try #require(try await repository.open())

            try await git.switchBranch("feature/日本語")

            #expect(try await currentBranch(repository) == "feature/日本語")
        }
    }

    /// リモートにだけある名前は、追跡するブランチを作って切り替える
    @Test func switchingToRemoteOnlyBranchCreatesTrackingBranch() async throws {
        try await TemporaryRepository.with { repository in
            try await addRemote(repository)
            try await repository.git(["branch", "topic"])
            try await repository.git(["push", "-q", "origin", "topic"])
            try await repository.git(["branch", "-D", "topic"])
            let git = try #require(try await repository.open())

            try await git.switchBranch("topic")

            #expect(try await currentBranch(repository) == "topic")
            let topic = try await git.branches().first { $0.name == "refs/heads/topic" }
            #expect(topic?.upstream == "refs/remotes/origin/topic")
        }
    }

    /// 未コミットの変更が上書きされる切り替えは git が断り、作業ツリーは変わらない
    @Test func switchThatWouldOverwriteChangesFails() async throws {
        try await TemporaryRepository.with { repository in
            try await repository.git(["checkout", "-q", "-b", "other"])
            try await commit(repository, "f.txt", "other")
            try await repository.git(["checkout", "-q", "main"])
            // main では未追跡の f.txt。other に切り替えると上書きされる
            try repository.write("f.txt", "my work\n")
            try repository.write("README.md", "edited\n")
            let git = try #require(try await repository.open())

            await #expect(throws: GitError.self) {
                try await git.switchBranch("other")
            }

            #expect(try await currentBranch(repository) == "main")
            #expect(try String(contentsOf: repository.url.appending(path: "f.txt"), encoding: .utf8) == "my work\n")
            #expect(try String(contentsOf: repository.url.appending(path: "README.md"), encoding: .utf8) == "edited\n")
        }
    }

    /// HEAD から作る。切り替えるかを選べる
    @Test func createsBranches() async throws {
        try await TemporaryRepository.with { repository in
            let head = try await repository.git(["rev-parse", "HEAD"])
            let git = try #require(try await repository.open())

            try await git.createBranch("kept", switchingTo: false)
            #expect(try await currentBranch(repository) == "main")
            #expect(try await repository.git(["rev-parse", "kept"]) == head)

            try await git.createBranch("feature/new", switchingTo: true)
            #expect(try await currentBranch(repository) == "feature/new")
            #expect(try await repository.git(["rev-parse", "feature/new"]) == head)

            // 既にある名前は git が断る
            await #expect(throws: GitError.self) {
                try await git.createBranch("kept", switchingTo: false)
            }
        }
    }

    /// 不正な名前は git を呼ばずに断る。`-` で始まる名前がオプションとして読まれない
    @Test func invalidNamesAreRejected() async throws {
        try await TemporaryRepository.with { repository in
            let git = try #require(try await repository.open())

            for name in ["", "-d", "--force", "a..b", "bad name", "HEAD", "@{-1}", "ends.lock", "x/"] {
                #expect(try await git.isValidBranchName(name) == false, "\(name)")
                await #expect(throws: GitBranchError.invalidName(name)) {
                    try await git.createBranch(name, switchingTo: true)
                }
                await #expect(throws: GitBranchError.invalidName(name)) {
                    try await git.switchBranch(name)
                }
            }
            for name in ["feature/x", "日本語", "fix-123"] {
                #expect(try await git.isValidBranchName(name), "\(name)")
            }
            #expect(try await repository.git(["branch", "--format=%(refname:short)"]) == "main\n")
        }
    }
}
