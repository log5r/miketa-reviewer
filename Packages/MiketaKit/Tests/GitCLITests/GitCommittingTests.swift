import Darwin
import Foundation
@testable import GitCLI
import GitKit
import ProcessKit
import Testing

/// コミット、`init`、進行中の操作（T37。設計書 5.1。仕様 GIT-04、GIT-09、GIT-10）
struct GitCommittingTests {
    // MARK: - 手助け

    private func head(_ repository: TemporaryRepository, _ revision: String = "HEAD") async throws -> String {
        try await repository.git(["rev-parse", revision]).trimmingCharacters(in: .newlines)
    }

    private func message(_ repository: TemporaryRepository, _ revision: String = "HEAD") async throws -> String {
        try await repository.git(["log", "-1", "--format=%B", revision])
    }

    private func commitAll(_ repository: TemporaryRepository, _ message: String) async throws {
        try await repository.git(["add", "--all"])
        try await repository.git(["commit", "-q", "-m", message])
    }

    private func standardError(of error: any Error) -> String {
        guard case .commandFailed(let record)? = error as? GitError else { return "" }
        return record.standardErrorText
    }

    /// main と other の両方で f.txt を変えた、競合する 2 つのブランチ
    private func makeConflictingBranches(_ repository: TemporaryRepository) async throws {
        try repository.write("f.txt", "base\n")
        try await commitAll(repository, "base")
        try await repository.git(["checkout", "-q", "-b", "other"])
        try repository.write("f.txt", "other\n")
        try await commitAll(repository, "other change")
        try await repository.git(["checkout", "-q", "main"])
        try repository.write("f.txt", "main\n")
        try await commitAll(repository, "main change")
    }

    // MARK: - コミット

    /// 複数行と日本語のメッセージを標準入力で渡し、そのまま記録する。`#` で始まる行も残る
    @Test func commitsMultilineJapaneseMessage() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("a.txt", "a\n")
            try await repository.git(["add", "a.txt"])
            let git = try #require(try await repository.open())
            let text = "件名を日本語で書く\n\n本文の 1 行目\n# 番号の付いた見出しではない\n- 箇条書き\n"

            let commit = try await git.commit(CommitRequest(message: text))

            #expect(commit.hex == (try await head(repository)))
            #expect(try await git.headCommitMessage() == text)
            #expect(try await repository.git(["status", "--porcelain"]) == "")
        }
    }

    /// amend は HEAD を置き換える。親は変わらない
    @Test func amendReplacesHead() async throws {
        try await TemporaryRepository.with { repository in
            let parent = try await head(repository)
            try repository.write("a.txt", "a\n")
            try await commitAll(repository, "first")
            try repository.write("b.txt", "b\n")
            try await repository.git(["add", "b.txt"])
            let git = try #require(try await repository.open())
            #expect(try await git.headCommitMessage() == "first\n")

            let commit = try await git.commit(CommitRequest(message: "amended\n", amend: true))

            #expect(try await head(repository, "\(commit.hex)^") == parent)
            #expect(try await message(repository) == "amended\n\n")
            #expect(try await repository.git(["ls-tree", "--name-only", "HEAD"]) == "README.md\na.txt\nb.txt\n")
        }
    }

    /// sign-off の trailer はコミッタの名前とメール
    @Test func signOffAddsTrailer() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("a.txt", "a\n")
            try await repository.git(["add", "a.txt"])
            let git = try #require(try await repository.open())

            _ = try await git.commit(CommitRequest(message: "signed\n", signOff: true))

            let trailer = try await repository.git(["log", "-1", "--format=%(trailers:key=Signed-off-by,valueonly)"])
            #expect(trailer.trimmingCharacters(in: .newlines) == "Miketa <miketa@example.com>")
        }
    }

    /// `pre-commit` フックが失敗したら、その出力が `commandFailed` の記録に入り、コミットしない
    @Test func failingHookIsReported() async throws {
        try await TemporaryRepository.with { repository in
            let hook = repository.gitDirectory("hooks/pre-commit")
            try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\necho 'lint failed: trailing whitespace'\nexit 1\n".utf8).write(to: hook)
            chmod(hook.path(percentEncoded: false), 0o755)
            try repository.write("a.txt", "a\n")
            try await repository.git(["add", "a.txt"])
            let before = try await head(repository)
            let git = try #require(try await repository.open())

            let error = await #expect(throws: GitError.self) {
                _ = try await git.commit(CommitRequest(message: "blocked\n"))
            }

            #expect(standardError(of: try #require(error)).contains("lint failed: trailing whitespace"))
            #expect(try await head(repository) == before)
        }
    }

    /// ステージしたものがなければ失敗する
    @Test func nothingStagedFails() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("untracked.txt", "u\n")
            let git = try #require(try await repository.open())

            await #expect(throws: GitError.self) {
                _ = try await git.commit(CommitRequest(message: "empty\n"))
            }
        }
    }

    /// 最初のコミットの前は、HEAD のメッセージがない。最初のコミットもできる
    @Test func firstCommit() async throws {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            try repository.write("a.txt", "a\n")
            try await repository.git(["add", "a.txt"])
            let git = try #require(try await repository.open())
            #expect(try await git.headCommitMessage() == nil)

            _ = try await git.commit(CommitRequest(message: "root\n"))

            #expect(try await git.headCommitMessage() == "root\n")
        }
    }

    // MARK: - マージ

    /// マージの競合を中止すると元に戻る
    @Test func abortingMergeRestores() async throws {
        try await TemporaryRepository.with { repository in
            try await makeConflictingBranches(repository)
            let before = try await head(repository)
            _ = try await repository.gitResult(["merge", "-q", "other"])
            let git = try #require(try await repository.open())
            #expect(try await git.status(includeIgnored: false).inProgressOperation == .merge)

            #expect(try await git.control(.merge, .abort) == .finished)

            #expect(try await head(repository) == before)
            #expect(try String(contentsOf: repository.url.appending(path: "f.txt"), encoding: .utf8) == "main\n")
            #expect(try await git.status(includeIgnored: false).inProgressOperation == nil)
            #expect(try await git.mergeMessage() == nil)
        }
    }

    /// マージの続行は、マージのメッセージでコミットする（計画 2 の K12）。続行とスキップの指示は git を呼ばずに断る
    @Test func continuingMergeByCommitting() async throws {
        try await TemporaryRepository.with { repository in
            try await makeConflictingBranches(repository)
            _ = try await repository.gitResult(["merge", "-q", "other"])
            let git = try #require(try await repository.open())
            let mergeMessage = try #require(try await git.mergeMessage())
            #expect(mergeMessage.hasPrefix("Merge branch 'other'"))
            #expect(!mergeMessage.contains("#"))

            for action in [OperationAction.continue, .skip] {
                await #expect(throws: GitOperationError.unsupported(.merge, action)) {
                    _ = try await git.control(.merge, action)
                }
            }

            try repository.write("f.txt", "resolved\n")
            try await repository.git(["add", "f.txt"])
            let commit = try await git.commit(CommitRequest(message: mergeMessage))

            let parents = try await repository.git(["log", "-1", "--format=%P", commit.hex]).split(separator: " ")
            #expect(parents.count == 2)
            #expect(try await git.status(includeIgnored: false).inProgressOperation == nil)
        }
    }

    // MARK: - リベース、チェリーピック

    /// リベースの停止でスキップすると次のコミットへ進み、競合を解いて続行すると終わる
    @Test func rebaseSkipAndContinue() async throws {
        try await TemporaryRepository.with { repository in
            try await makeConflictingBranches(repository)
            // other に、競合する変更をもう 1 つ足す
            try await repository.git(["checkout", "-q", "other"])
            try repository.write("f.txt", "other again\n")
            try await commitAll(repository, "other second")
            let git = try #require(try await repository.open())

            _ = try await repository.gitResult(["rebase", "main"])
            #expect(try await git.status(includeIgnored: false).inProgressOperation == .rebase)

            // 解決していない競合が残っていると、続行できない
            await #expect(throws: GitError.self) {
                _ = try await git.control(.rebase, .continue)
            }
            // 1 つ目（other change）を飛ばす。2 つ目も f.txt で競合して止まる
            #expect(try await git.control(.rebase, .skip) == .stopped)
            #expect(try await git.status(includeIgnored: false).inProgressOperation == .rebase)

            try repository.write("f.txt", "resolved\n")
            try await repository.git(["add", "f.txt"])
            #expect(try await git.control(.rebase, .continue) == .finished)

            #expect(try await git.status(includeIgnored: false).inProgressOperation == nil)
            // 続行は git の既定のメッセージ（元のコミットのもの）
            #expect(try await message(repository) == "other second\n\n")
            #expect(try await repository.git(["log", "--format=%s", "main..HEAD"]) == "other second\n")
        }
    }

    /// チェリーピックの競合を解いて続行する
    @Test func cherryPickContinue() async throws {
        try await TemporaryRepository.with { repository in
            try await makeConflictingBranches(repository)
            let picked = try await head(repository, "other")
            let git = try #require(try await repository.open())

            _ = try await repository.gitResult(["cherry-pick", picked])
            #expect(try await git.status(includeIgnored: false).inProgressOperation == .cherryPick)
            try repository.write("f.txt", "resolved\n")
            try await repository.git(["add", "f.txt"])

            #expect(try await git.control(.cherryPick, .continue) == .finished)

            #expect(try await git.status(includeIgnored: false).inProgressOperation == nil)
            #expect(try await message(repository) == "other change\n\n")
        }
    }

    @Test func mergeMessageDropsCommentLines() {
        let text = "Merge branch 'x'\n\n# Conflicts:\n#\tf.txt\n\n"
        #expect(GitRepository.strippingComments(text) == "Merge branch 'x'")
    }

    // MARK: - init（仕様 GIT-10）

    /// リポジトリでないフォルダで init すると、開ける
    @Test func initializeMakesRepository() async throws {
        try await TemporaryRepository.with { repository in
            let folder = repository.root.appending(path: "plain", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(try await repository.open(folder) == nil)

            var configuration = GitRepositoryExecutor.Configuration()
            configuration.environmentOverrides = TemporaryRepository.isolation
            try await GitRepository.initialize(
                folder: folder, git: repository.git, environment: repository.shellEnvironment, configuration: configuration
            )

            let opened = try #require(try await repository.open(folder))
            #expect(opened.location.workTree.path(percentEncoded: false) == folder.path(percentEncoded: false))
        }
    }
}
