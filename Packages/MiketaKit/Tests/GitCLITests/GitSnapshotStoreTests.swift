import Darwin
import Foundation
@testable import GitCLI
import GitKit
import ProcessKit
import Testing

/// 破棄の前のスナップショットと、追跡中のファイルの破棄（T36。設計書 5.3 の手順 6、5.4、仕様 10.7、GIT-03、NFR-07）
struct GitSnapshotStoreTests {
    // MARK: - 手助け

    /// ユーザーの状態（記録の前後で変わってはならないもの）。
    ///
    /// インデックスは項目（`ls-files -s`）で比べる。ファイルのバイト列は、この関数の `git status` が stat の情報を
    /// 書き直すことがあるので、記録の直前と直後に別に比べる
    private struct UserState: Equatable {
        var index: String
        var head: String
        var stash: String
        var status: String
        var files: [String: Data]
    }

    private func userState(_ repository: TemporaryRepository) async throws -> UserState {
        let index = try await repository.git(["ls-files", "-s", "-z"])
        let head = try await repository.gitResult(["rev-parse", "--verify", "--quiet", "HEAD"])
        let stash = try await repository.gitResult(["rev-parse", "--verify", "--quiet", "refs/stash"])
        let status = try await repository.git(["status", "--porcelain=v2", "-z", "--untracked-files=all"])
        var files: [String: Data] = [:]
        let root = repository.url.path(percentEncoded: false)
        let paths = (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? []
        do {
            for path in paths where !path.hasPrefix(".git") {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: root + "/" + path, isDirectory: &isDirectory), !isDirectory.boolValue {
                    files[path] = try Data(contentsOf: repository.url.appending(path: path))
                }
            }
        }
        return UserState(
            index: index,
            head: String(decoding: head.standardOutput, as: UTF8.self),
            stash: String(decoding: stash.standardOutput, as: UTF8.self),
            status: status,
            files: files
        )
    }

    /// スナップショットのツリーの中身（パス → 内容）
    private func treeContents(_ repository: TemporaryRepository, _ commit: ObjectID) async throws -> [String: String] {
        let names = try await repository.git(["ls-tree", "-r", "--name-only", "-z", commit.hex])
        var result: [String: String] = [:]
        for name in names.split(separator: "\0") {
            result[String(name)] = try await repository.git(["show", "\(commit.hex):\(name)"])
        }
        return result
    }

    private func refs(_ repository: TemporaryRepository) async throws -> [String] {
        try await repository.git(["for-each-ref", "--format=%(refname)", "refs/miketa/"])
            .split(separator: "\n").map(String.init)
    }

    private func temporaryIndexes(_ repository: TemporaryRepository) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: repository.gitDirectory("miketa").path(percentEncoded: false))) ?? []
    }

    // MARK: - 記録

    /// 記録の前後で、ユーザーのインデックス、HEAD、`refs/stash`、作業ツリーが変わらない。スナップショットは作業ツリーの全体を持つ
    @Test func recordingLeavesUserStateUntouched() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("tracked.txt", "one\n")
            try repository.write("staged.txt", "s\n")
            try await repository.git(["add", "."])
            try await repository.git(["commit", "-q", "-m", "base"])
            // スタッシュを作る
            try repository.write("tracked.txt", "stashed\n")
            try await repository.git(["stash", "-q"])
            // ステージした変更、ステージしていない変更、削除、未追跡
            try repository.write("staged.txt", "staged change\n")
            try await repository.git(["add", "staged.txt"])
            try repository.write("staged.txt", "staged change\nand more\n")
            try repository.write("tracked.txt", "two\n")
            try FileManager.default.removeItem(at: repository.url.appending(path: "README.md"))
            try repository.write("dir/untracked.txt", "u\n")
            try repository.write(".gitignore", "ignored.log\n")
            try repository.write("ignored.log", "i\n")
            let git = try #require(try await repository.open())
            let before = try await userState(repository)
            let indexBytes = try Data(contentsOf: repository.gitDirectory("index"))

            let snapshot = try await git.record(.preDiscard, scope: .local)

            #expect(try Data(contentsOf: repository.gitDirectory("index")) == indexBytes)
            #expect(try await userState(repository) == before)
            #expect(snapshot.refName == "refs/miketa/main/local/000001-pre-discard")
            #expect(snapshot.excluded == [])
            #expect(try await treeContents(repository, snapshot.commit) == [
                ".gitignore": "ignored.log\n",
                "dir/untracked.txt": "u\n",
                "staged.txt": "staged change\nand more\n",
                "tracked.txt": "two\n",
            ])
            // 親は HEAD。作者は固定の名前
            let head = try await repository.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
            #expect(try await repository.git(["rev-parse", "\(snapshot.commit.hex)^"]).trimmingCharacters(in: .newlines) == head)
            #expect(try await repository.git(["log", "-1", "--format=%an <%ae>", snapshot.commit.hex]) == "MiketaReviewer <miketa@invalid>\n")
            // 一時インデックスは残らない。reflog も作らない
            #expect(temporaryIndexes(repository) == [])
            #expect(try await repository.gitResult(["reflog", "exists", snapshot.refName]).isSuccess == false)
        }
    }

    /// フック（`post-index-change`、`reference-transaction`）が動かない。ユーザーの設定に名前がなく、署名の設定があっても記録できる
    @Test func hooksDoNotRun() async throws {
        try await TemporaryRepository.with { repository in
            let marker = repository.root.appending(path: "hook-ran")
            for hook in ["post-index-change", "reference-transaction", "pre-commit", "post-commit"] {
                let file = repository.gitDirectory("hooks/\(hook)")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\necho \(hook) >> '\(marker.path(percentEncoded: false))'\n".utf8).write(to: file)
                chmod(file.path(percentEncoded: false), 0o755)
            }
            try await repository.git(["config", "commit.gpgSign", "true"])
            try await repository.git(["config", "core.splitIndex", "true"])
            try repository.write("a.txt", "a\n")
            // 準備の git でもフックは動くので、ここまでの印は消す
            try? FileManager.default.removeItem(at: marker)
            let git = try #require(try await repository.open())

            _ = try await git.record(.preDiscard, scope: .local)

            #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        }
    }

    /// 最初のコミットの前でも記録できる（親のないコミット）
    @Test func recordsBeforeFirstCommit() async throws {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            try repository.write("a.txt", "a\n")
            try repository.write("b.txt", "b\n")
            try await repository.git(["add", "a.txt"])
            let git = try #require(try await repository.open())

            let snapshot = try await git.record(.preDiscard, scope: .local)

            #expect(try await treeContents(repository, snapshot.commit) == ["a.txt": "a\n", "b.txt": "b\n"])
            #expect(try await repository.gitResult(["rev-parse", "--verify", "--quiet", "\(snapshot.commit.hex)^"]).isSuccess == false)
            #expect(try await repository.gitResult(["rev-parse", "--verify", "--quiet", "HEAD"]).isSuccess == false)
        }
    }

    /// 上限を超えた未追跡ファイルとネストしたリポジトリを除き、trailer に書く。アプリ専用の除外も効く
    @Test func excludesLargeFilesAndNestedRepositories() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("small.txt", "1234\n")
            try repository.write("big.bin", Data(repeating: 7, count: 100))
            try repository.write("we\"ird.bin", Data(repeating: 7, count: 100))
            try repository.write("nested/inner.txt", "x\n")
            try await repository.git(["init", "-q"], in: repository.url.appending(path: "nested"))
            try repository.write("build/out.o", "object\n")
            let exclude = repository.root.appending(path: "snapshot-exclude")
            try Data("build/\n".utf8).write(to: exclude)
            var configuration = GitRepositoryExecutor.Configuration()
            configuration.environmentOverrides = TemporaryRepository.isolation
            let git = try #require(try await GitRepository.open(
                folder: repository.url,
                git: repository.git,
                environment: repository.shellEnvironment,
                configuration: configuration,
                snapshotConfiguration: GitSnapshotStore.Configuration(untrackedSizeLimit: 50, excludeFile: exclude)
            ))

            let snapshot = try await git.record(.preDiscard, scope: .local)

            #expect(Set(snapshot.excluded) == [
                SnapshotExclusion(path: RepoPath("big.bin"), reason: .tooLarge(size: 100)),
                SnapshotExclusion(path: RepoPath("we\"ird.bin"), reason: .tooLarge(size: 100)),
                SnapshotExclusion(path: RepoPath("nested/"), reason: .nestedRepository),
            ])
            #expect(Set(try await treeContents(repository, snapshot.commit).keys) == ["README.md", "small.txt"])
            let trailers = try await repository.git(["log", "-1", "--format=%(trailers:key=Miketa-Excluded,valueonly)", snapshot.commit.hex])
            #expect(Set(trailers.split(separator: "\n").map(String.init)) == [
                "too-large 100 big.bin",
                "too-large 100 \"we\\\"ird.bin\"",
                "nested-repository nested/",
            ])
            let kind = try await repository.git(["log", "-1", "--format=%(trailers:key=Miketa-Kind,valueonly)", snapshot.commit.hex])
            #expect(kind.trimmingCharacters(in: .newlines) == "pre-discard")
        }
    }

    /// 連番は記録ごとに増える。リンクしたワークツリーは、その名前を識別子にする
    @Test func refNamesFollowTheDesign() async throws {
        try await TemporaryRepository.with { repository in
            let git = try #require(try await repository.open())
            let first = try await git.record(.preDiscard, scope: .local)
            let second = try await git.record(.preDiscard, scope: .local)
            #expect(first.refName == "refs/miketa/main/local/000001-pre-discard")
            #expect(second.refName == "refs/miketa/main/local/000002-pre-discard")

            let linked = repository.root.appending(path: "linked", directoryHint: .isDirectory)
            try await repository.git(["worktree", "add", "-q", "-b", "side", linked.path(percentEncoded: false)])
            let linkedGit = try #require(try await repository.open(linked))
            let third = try await linkedGit.record(.preDiscard, scope: .local)
            #expect(third.refName == "refs/miketa/linked/local/000001-pre-discard")
            // 参照は共有の場所にあり、主ワークツリーからも見える
            #expect(Set(try await refs(repository)) == [first.refName, second.refName, third.refName])
            // 一時インデックスは、ワークツリーごとの git ディレクトリに作って消す
            #expect(temporaryIndexes(repository) == [])
        }
    }

    /// 同時に記録しても、連番が重ならない
    @Test func concurrentRecordsGetDistinctRefs() async throws {
        try await TemporaryRepository.with { repository in
            let first = try #require(try await repository.open())
            let second = try #require(try await repository.open())
            async let a = first.record(.preDiscard, scope: .local)
            async let b = second.record(.preDiscard, scope: .local)
            let names = try await [a.refName, b.refName]
            #expect(Set(names) == ["refs/miketa/main/local/000001-pre-discard", "refs/miketa/main/local/000002-pre-discard"])
        }
    }

    /// `MERGE_HEAD` があれば trailer に書く
    @Test func mergeHeadIsRecorded() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("f.txt", "base\n")
            try await repository.git(["add", "f.txt"])
            try await repository.git(["commit", "-q", "-m", "base"])
            try await repository.git(["checkout", "-q", "-b", "other"])
            try repository.write("f.txt", "other\n")
            try await repository.git(["commit", "-q", "-am", "other"])
            try await repository.git(["checkout", "-q", "main"])
            try repository.write("f.txt", "main\n")
            try await repository.git(["commit", "-q", "-am", "main"])
            _ = try await repository.gitResult(["merge", "-q", "other"])
            let other = try await repository.git(["rev-parse", "other"]).trimmingCharacters(in: .newlines)
            let git = try #require(try await repository.open())

            let snapshot = try await git.record(.preDiscard, scope: .local)

            let trailer = try await repository.git(["log", "-1", "--format=%(trailers:key=Miketa-Merge-Head,valueonly)", snapshot.commit.hex])
            #expect(trailer.trimmingCharacters(in: .newlines) == other)
            // 競合中の作業ツリーの内容も記録する
            #expect(try await treeContents(repository, snapshot.commit)["f.txt"]?.contains("<<<<<<<") == true)
        }
    }

    /// 記録に失敗したら投げ、参照を作らず、一時インデックスを残さない
    @Test func failedRecordLeavesNothing() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("a.txt", "a\n")
            let git = try #require(try await repository.open())
            // 一時インデックスのディレクトリを作れなくする
            try Data().write(to: repository.gitDirectory("miketa"))

            await #expect(throws: (any Error).self) {
                _ = try await git.record(.preDiscard, scope: .local)
            }
            #expect(try await refs(repository) == [])
        }
    }

    /// 開くときに、動いていないプロセスの一時インデックスを消し、動いているものは残す
    @Test func staleTemporaryIndexesAreRemovedOnOpen() async throws {
        try await TemporaryRepository.with { repository in
            let directory = repository.gitDirectory("miketa")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // 動いていない pid（pid_t の最大に近い値）と、このプロセス
            let stale = "index-99999-\(UUID().uuidString)"
            let alive = "index-\(getpid())-\(UUID().uuidString)"
            for name in [stale, alive, "other-file"] {
                try Data("x".utf8).write(to: directory.appending(path: name))
            }

            _ = try #require(try await repository.open())

            #expect(Set(temporaryIndexes(repository)) == [alive, "other-file"])
        }
    }

    // MARK: - 破棄（追跡中のファイル）

    /// 変更と削除をインデックスの内容へ戻す。ステージした内容が戻り先になる。git の変換を通して書く
    @Test func discardRestoresWorkingTreeFromIndex() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitattributes", "crlf.txt text eol=crlf\n")
            try repository.write("crlf.txt", "a\r\nb\r\n")
            try repository.write("staged.txt", "s\n")
            try repository.write("gone.txt", "g\n")
            try await repository.git(["add", "."])
            try await repository.git(["commit", "-q", "-m", "base"])
            try repository.write("crlf.txt", "changed\r\n")
            try repository.write("staged.txt", "staged\n")
            try await repository.git(["add", "staged.txt"])
            try repository.write("staged.txt", "staged\nthen edited\n")
            try FileManager.default.removeItem(at: repository.url.appending(path: "gone.txt"))
            try repository.write("untracked.txt", "u\n")
            let git = try #require(try await repository.open())

            try await git.discard([RepoPath("crlf.txt"), RepoPath("staged.txt"), RepoPath("gone.txt")])

            #expect(try Data(contentsOf: repository.url.appending(path: "crlf.txt")) == Data("a\r\nb\r\n".utf8))
            #expect(try Data(contentsOf: repository.url.appending(path: "staged.txt")) == Data("staged\n".utf8))
            #expect(try Data(contentsOf: repository.url.appending(path: "gone.txt")) == Data("g\n".utf8))
            // ステージした変更と未追跡のファイルは残る
            #expect(try await repository.git(["diff", "--cached", "--name-only"]) == "staged.txt\n")
            #expect(FileManager.default.fileExists(atPath: repository.url.appending(path: "untracked.txt").path(percentEncoded: false)))
        }
    }

    /// 最初のコミットの前でも、インデックスの内容へ戻せる
    @Test func discardBeforeFirstCommit() async throws {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            try repository.write("a.txt", "a\n")
            try await repository.git(["add", "a.txt"])
            try repository.write("a.txt", "changed\n")
            let git = try #require(try await repository.open())

            try await git.discard([RepoPath("a.txt")])

            #expect(try Data(contentsOf: repository.url.appending(path: "a.txt")) == Data("a\n".utf8))
        }
    }

    // MARK: - 形

    @Test func refComponentIsZeroPadded() {
        #expect(GitSnapshotStore.refComponent(number: 1, kind: .preDiscard) == "000001-pre-discard")
        #expect(GitSnapshotStore.refComponent(number: 1_234_567, kind: .preDiscard) == "1234567-pre-discard")
    }

    @Test func pathsAreQuotedOnlyWhenNeeded() {
        #expect(GitSnapshotStore.quoted(RepoPath("dir/日本語 file.txt")) == "dir/日本語 file.txt")
        #expect(GitSnapshotStore.quoted(RepoPath("a\"b\\c\td")) == "\"a\\\"b\\\\c\\td\"")
        #expect(GitSnapshotStore.quoted(RepoPath(bytes: [0x61, 0xFF, 0x0A])) == "\"a\\377\\n\"")
    }
}
