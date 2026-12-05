import Foundation
@testable import GitCLI
import GitKit
import ProcessKit
import Testing

/// リポジトリの検出、状態、進行中の操作、内容、一覧（設計書 5.2、計画 2 の T33）
struct GitRepositoryTests {
    // MARK: 検出

    @Test func opensTheRepository() async throws {
        try await TemporaryRepository.with { repository in
            let opened = try #require(try await repository.open())
            #expect(opened.location.workTree == repository.url)
            #expect(opened.location.gitDirectory == repository.gitDirectory(""))
            #expect(opened.location.commonGitDirectory == repository.gitDirectory(""))
            #expect(!opened.location.isLinkedWorktree)
        }
    }

    @Test func subfolderOpensTheWholeRepository() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("sub/inner.txt", "inner\n")
            try repository.write("README.md", "changed\n")
            let opened = try #require(try await repository.open(repository.url.appending(path: "sub")))
            #expect(opened.location.workTree == repository.url)
            // 状態はリポジトリ全体（K6）。サブフォルダの外の変更も入る
            let status = try await opened.status(includeIgnored: false)
            #expect(Set(status.entries.map(\.path)) == [RepoPath("README.md"), RepoPath("sub/inner.txt")])
        }
    }

    @Test func linkedWorktreeIsOpened() async throws {
        try await TemporaryRepository.with { repository in
            let worktree = repository.root.appending(path: "wt", directoryHint: .isDirectory)
            try await repository.git(["worktree", "add", "-q", "-b", "feature", worktree.path(percentEncoded: false)])
            let opened = try #require(try await repository.open(worktree))
            #expect(opened.location.workTree == worktree)
            #expect(opened.location.gitDirectory == repository.gitDirectory("worktrees/wt/"))
            #expect(opened.location.commonGitDirectory == repository.gitDirectory(""))
            #expect(opened.location.isLinkedWorktree)
            let status = try await opened.status(includeIgnored: false)
            #expect(status.branch.head == .branch("feature"))
        }
    }

    @Test func folderOutsideARepositoryIsNotARepository() async throws {
        try await TemporaryRepository.with { repository in
            let opened1 = try await repository.open(repository.home)
            #expect(opened1 == nil)
        }
    }

    @Test func gitDirectoryIsNotAWorkTree() async throws {
        try await TemporaryRepository.with { repository in
            let opened2 = try await repository.open(repository.gitDirectory(""))
            #expect(opened2 == nil)
            let opened3 = try await repository.open(repository.gitDirectory("refs"))
            #expect(opened3 == nil)
        }
    }

    // MARK: 状態

    @Test func statusClassifiesEachKindOfChange() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitignore", "*.log\nbuild/\n")
            for name in ["modified", "deleted", "staged-deleted", "renamed-old"] {
                try repository.write("\(name).txt", "\(name) 1\n\(name) 2\n\(name) 3\n")
            }
            try await repository.git(["add", "."])
            try await repository.git(["commit", "-q", "-m", "base"])

            try repository.write("modified.txt", "changed\n")
            try FileManager.default.removeItem(at: repository.url.appending(path: "deleted.txt"))
            try await repository.git(["rm", "-q", "staged-deleted.txt"])
            try await repository.git(["mv", "renamed-old.txt", "renamed-new.txt"])
            try repository.write("added.txt", "added\n")
            try await repository.git(["add", "added.txt"])
            try repository.write("dir/nested/untracked.txt", "untracked\n")
            try repository.write("build/out.o", "binary\n")
            try repository.write("debug.log", "log\n")

            let opened = try #require(try await repository.open())
            let status = try await opened.status(includeIgnored: true)
            var tracked: [RepoPath: TrackedChange] = [:]
            var untracked: [RepoPath] = []
            var ignored: [RepoPath] = []
            for entry in status.entries {
                switch entry {
                case .tracked(let change): tracked[change.path] = change
                case .untracked(let path): untracked.append(path)
                case .ignored(let path): ignored.append(path)
                case .conflict: Issue.record("Unexpected conflict")
                }
            }
            #expect(tracked[RepoPath("modified.txt")]?.unstaged == .modified)
            #expect(tracked[RepoPath("modified.txt")]?.staged == nil)
            #expect(tracked[RepoPath("deleted.txt")]?.unstaged == .deleted)
            #expect(tracked[RepoPath("staged-deleted.txt")]?.staged == .deleted)
            #expect(tracked[RepoPath("added.txt")]?.staged == .added)
            let renamed = try #require(tracked[RepoPath("renamed-new.txt")])
            #expect(renamed.staged == .renamed)
            #expect(renamed.originalPath == RepoPath("renamed-old.txt"))
            // 未追跡はファイル単位、無視したディレクトリは 1 項目
            #expect(untracked == [RepoPath("dir/nested/untracked.txt")])
            #expect(Set(ignored) == [RepoPath("build/"), RepoPath("debug.log")])
            #expect(status.inProgressOperation == nil)

            let withoutIgnored = try await opened.status(includeIgnored: false)
            #expect(!withoutIgnored.entries.contains { if case .ignored = $0 { true } else { false } })
        }
    }

    @Test func nonUTF8PathIsKept() async throws {
        try await TemporaryRepository.with { repository in
            let blob = try await repository.git(["hash-object", "-w", "--stdin"], input: Data("bad\n".utf8))
                .trimmingCharacters(in: .newlines)
            let path = RepoPath(bytes: Array("bad-".utf8) + [0xFF] + Array(".txt".utf8))
            // APFS は UTF-8 でないファイル名を作れないので、インデックスにだけ置く
            var input = Data("100644 \(blob)\t".utf8)
            input.append(contentsOf: path.bytes)
            input.append(0)
            try await repository.git(["update-index", "--add", "-z", "--index-info"], input: input)

            let opened = try #require(try await repository.open())
            let status = try await opened.status(includeIgnored: false)
            let change = try #require(status.entries.compactMap { entry -> TrackedChange? in
                if case .tracked(let change) = entry { change } else { nil }
            }.first { $0.path == path })
            #expect(!change.path.isValidUTF8)
            #expect(change.staged == .added)
            #expect(try await opened.readBlob(.index, path: path, form: .stored) == Data("bad\n".utf8))
            #expect(try await opened.readBlob(.index, path: path, form: .workingTree) == Data("bad\n".utf8))
            #expect(try await opened.listFiles().contains(path))
        }
    }

    @Test func statusBeforeTheFirstCommit() async throws {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            try repository.write("first.txt", "first\n")
            try await repository.git(["add", "first.txt"])
            let opened = try #require(try await repository.open())
            let status = try await opened.status(includeIgnored: false)
            #expect(status.branch.commit == nil)
            #expect(status.branch.head == .branch("main"))
            #expect(status.entries.map(\.path) == [RepoPath("first.txt")])
            #expect(try await opened.readBlob(.head, path: RepoPath("first.txt"), form: .stored) == nil)
            #expect(try await opened.readBlob(.head, path: RepoPath("first.txt"), form: .workingTree) == nil)
            #expect(try await opened.readBlob(.index, path: RepoPath("first.txt"), form: .stored) == Data("first\n".utf8))
        }
    }

    // MARK: 進行中の操作

    /// README.md を theirs と main で別々に変える
    func makeDivergedBranches(_ repository: TemporaryRepository) async throws {
        try await repository.git(["checkout", "-q", "-b", "theirs"])
        try repository.write("README.md", "theirs\n")
        try await repository.git(["commit", "-q", "-am", "theirs"])
        try await repository.git(["checkout", "-q", "main"])
        try repository.write("README.md", "ours\n")
        try await repository.git(["commit", "-q", "-am", "ours"])
    }

    @Test func mergeWithConflictIsInProgress() async throws {
        try await TemporaryRepository.with { repository in
            try await makeDivergedBranches(repository)
            let stopped = try await repository.gitResult(["merge", "-q", "theirs"])
            #expect(!stopped.isSuccess)
            let opened = try #require(try await repository.open())
            let status = try await opened.status(includeIgnored: false)
            #expect(status.inProgressOperation == .merge)
            guard case .conflict(let conflict) = status.entries.first else {
                Issue.record("Expected a conflict, got \(status.entries)")
                return
            }
            #expect(conflict.path == RepoPath("README.md"))
            #expect(conflict.kind == .bothModified)
            // 競合中のパスは、git の一覧に 1 回だけ出る
            #expect(try await opened.listFiles().filter { $0 == RepoPath("README.md") }.count == 1)
        }
    }

    @Test func stoppedRebaseIsInProgress() async throws {
        try await TemporaryRepository.with { repository in
            try await makeDivergedBranches(repository)
            let stopped = try await repository.gitResult(["rebase", "theirs"])
            #expect(!stopped.isSuccess)
            let opened = try #require(try await repository.open())
            #expect(try await opened.status(includeIgnored: false).inProgressOperation == .rebase)
        }
    }

    @Test func stoppedCherryPickIsInProgress() async throws {
        try await TemporaryRepository.with { repository in
            try await makeDivergedBranches(repository)
            let stopped = try await repository.gitResult(["cherry-pick", "theirs"])
            #expect(!stopped.isSuccess)
            let opened = try #require(try await repository.open())
            #expect(try await opened.status(includeIgnored: false).inProgressOperation == .cherryPick)
        }
    }

    @Test func stoppedRevertIsInProgress() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("README.md", "a\n")
            try await repository.git(["commit", "-q", "-am", "a"])
            try repository.write("README.md", "b\n")
            try await repository.git(["commit", "-q", "-am", "b"])
            let stopped = try await repository.gitResult(["revert", "--no-edit", "HEAD~1"])
            #expect(!stopped.isSuccess)
            let opened = try #require(try await repository.open())
            #expect(try await opened.status(includeIgnored: false).inProgressOperation == .revert)
        }
    }

    @Test func operationInALinkedWorktreeBelongsToThatWorktree() async throws {
        try await TemporaryRepository.with { repository in
            try await makeDivergedBranches(repository)
            let worktree = repository.root.appending(path: "wt", directoryHint: .isDirectory)
            try await repository.git(["worktree", "add", "-q", "-b", "other", worktree.path(percentEncoded: false), "main"])
            let stopped = try await repository.gitResult(["merge", "-q", "theirs"], in: worktree)
            #expect(!stopped.isSuccess)
            let linked = try #require(try await repository.open(worktree))
            let main = try #require(try await repository.open())
            #expect(try await linked.status(includeIgnored: false).inProgressOperation == .merge)
            #expect(try await main.status(includeIgnored: false).inProgressOperation == nil)
        }
    }

    @Test(arguments: [
        ([String: String](), nil as InProgressOperation?),
        (["rebase-merge/head-name": "x"], .rebase),
        (["rebase-apply/next": "1"], .rebase),
        (["rebase-apply/applying": "", "rebase-apply/next": "1"], nil),
        (["MERGE_HEAD": "x"], .merge),
        (["CHERRY_PICK_HEAD": "x"], .cherryPick),
        (["REVERT_HEAD": "x"], .revert),
        (["sequencer/todo": "# comment\npick abc first\n"], .cherryPick),
        (["sequencer/todo": "revert abc first\n"], .revert),
        (["sequencer/todo": "\n"], nil),
        (["rebase-merge/head-name": "x", "MERGE_HEAD": "x"], .rebase),
    ])
    func operationIsJudgedFromFiles(files: [String: String], expected: InProgressOperation?) throws {
        let directory = URL(filePath: NSTemporaryDirectory())
            .appending(path: "GitCLITests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, contents) in files {
            let file = directory.appending(path: name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(GitRepository.inProgressOperation(in: directory) == expected)
    }

    // MARK: 内容

    @Test func readsHeadIndexAndRevision() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("README.md", "second\n")
            try await repository.git(["commit", "-q", "-am", "second"])
            try repository.write("README.md", "staged\n")
            try await repository.git(["add", "README.md"])
            let opened = try #require(try await repository.open())
            let path = RepoPath("README.md")
            #expect(try await opened.readBlob(.head, path: path, form: .stored) == Data("second\n".utf8))
            #expect(try await opened.readBlob(.index, path: path, form: .stored) == Data("staged\n".utf8))
            #expect(try await opened.readBlob(.revision("HEAD~1"), path: path, form: .stored) == Data("hello\n".utf8))
            #expect(try await opened.readBlob(.revision("HEAD~1"), path: path, form: .workingTree) == Data("hello\n".utf8))
        }
    }

    @Test func missingContentIsNil() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("dir/file.txt", "x\n")
            try await repository.git(["add", "."])
            try await repository.git(["commit", "-q", "-m", "dir"])
            let opened = try #require(try await repository.open())
            for form in [BlobForm.stored, .workingTree] {
                #expect(try await opened.readBlob(.head, path: RepoPath("no-such.txt"), form: form) == nil)
                #expect(try await opened.readBlob(.revision("no-such-branch"), path: RepoPath("README.md"), form: form) == nil)
                // ディレクトリは blob でない
                #expect(try await opened.readBlob(.head, path: RepoPath("dir"), form: form) == nil)
            }
        }
    }

    // MARK: 作業ツリーのファイル（T55）

    /// サブフォルダを開いたときのワークスペースの外のファイルを、作業ツリーの根からのパスで読む
    @Test func readsWorkingTreeFilesOutsideTheOpenedFolder() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("sub/inner.txt", "inner\n")
            try repository.write("README.md", "changed\n")
            try repository.write("docs/empty.txt", "")
            try FileManager.default.createSymbolicLink(
                atPath: repository.url.appending(path: "link").path(percentEncoded: false), withDestinationPath: "no/such/target"
            )
            let opened = try #require(try await repository.open(repository.url.appending(path: "sub")))
            #expect(try await opened.readWorkingTreeFile(RepoPath("README.md"), maxSize: 1_024) == Data("changed\n".utf8))
            #expect(try await opened.readWorkingTreeFile(RepoPath("docs/empty.txt"), maxSize: 1_024) == Data())
            // リンクはたどらず、リンク先のパスの文字列（壊れたリンクも読める）
            #expect(try await opened.readWorkingTreeFile(RepoPath("link"), maxSize: 1_024) == Data("no/such/target".utf8))
            // ない、ディレクトリ、作業ツリーの外を指しうるパスは nil
            #expect(try await opened.readWorkingTreeFile(RepoPath("gone.txt"), maxSize: 1_024) == nil)
            #expect(try await opened.readWorkingTreeFile(RepoPath("README.md/x"), maxSize: 1_024) == nil)
            #expect(try await opened.readWorkingTreeFile(RepoPath("docs"), maxSize: 1_024) == nil)
            #expect(try await opened.readWorkingTreeFile(RepoPath("../repo/README.md"), maxSize: 1_024) == nil)
            #expect(try await opened.readWorkingTreeFile(RepoPath("/etc/hosts"), maxSize: 1_024) == nil)
            #expect(try await opened.readWorkingTreeFile(RepoPath(""), maxSize: 1_024) == nil)
            // 途中の要素がシンボリックリンクなら、その下はないものとする（リンク先を読まない）
            let outside = repository.root.appending(path: "outside", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data("secret\n".utf8).write(to: outside.appending(path: "a.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: repository.url.appending(path: "linked").path(percentEncoded: false),
                withDestinationPath: outside.path(percentEncoded: false)
            )
            #expect(try await opened.readWorkingTreeFile(RepoPath("linked/a.txt"), maxSize: 1_024) == nil)
            #expect(try await opened.readWorkingTreeFile(RepoPath("linked"), maxSize: 1_024) == Data(outside.path(percentEncoded: false).utf8))
            // 上限を超えたら投げる
            await #expect(throws: CocoaError.self) {
                try await opened.readWorkingTreeFile(RepoPath("README.md"), maxSize: 3)
            }
        }
    }

    @Test func emptyFileIsEmptyData() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("empty.txt", "")
            try await repository.git(["add", "empty.txt"])
            let opened = try #require(try await repository.open())
            #expect(try await opened.readBlob(.index, path: RepoPath("empty.txt"), form: .stored) == Data())
            #expect(try await opened.readBlob(.index, path: RepoPath("empty.txt"), form: .workingTree) == Data())
        }
    }

    @Test func autocrlfContentHasTheWorkingTreeForm() async throws {
        try await TemporaryRepository.with { repository in
            try await repository.git(["config", "core.autocrlf", "true"])
            let disk = Data("one\r\ntwo\r\n".utf8)
            try repository.write("crlf file.txt", disk)
            try await repository.git(["add", "crlf file.txt"])
            try await repository.git(["commit", "-q", "-m", "crlf"])
            let opened = try #require(try await repository.open())
            let path = RepoPath("crlf file.txt")
            for source in [BlobSource.head, .index] {
                #expect(try await opened.readBlob(source, path: path, form: .stored) == Data("one\ntwo\n".utf8))
                #expect(try await opened.readBlob(source, path: path, form: .workingTree) == disk)
            }
        }
    }

    @Test func eolAttributeContentHasTheWorkingTreeForm() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitattributes", "*.txt eol=crlf\n")
            let disk = Data("one\r\ntwo\r\n".utf8)
            try repository.write("eol.txt", disk)
            try await repository.git(["add", ".gitattributes", "eol.txt"])
            let opened = try #require(try await repository.open())
            let path = RepoPath("eol.txt")
            #expect(try await opened.readBlob(.index, path: path, form: .stored) == Data("one\ntwo\n".utf8))
            #expect(try await opened.readBlob(.index, path: path, form: .workingTree) == disk)
        }
    }

    @Test func workingTreeEncodingContentHasTheWorkingTreeForm() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitattributes", "*.u16 working-tree-encoding=UTF-16LE\n")
            let disk = try #require("こんにちは\nworld\n".data(using: .utf16LittleEndian))
            try repository.write("text.u16", disk)
            try await repository.git(["add", ".gitattributes", "text.u16"])
            let opened = try #require(try await repository.open())
            let path = RepoPath("text.u16")
            #expect(try await opened.readBlob(.index, path: path, form: .stored) == Data("こんにちは\nworld\n".utf8))
            #expect(try await opened.readBlob(.index, path: path, form: .workingTree) == disk)
        }
    }

    /// 改行を含む名前が要求した側にないとき、nil を返す（git の応答の名前にも改行が入る）。ある側は内容を読める
    @Test func missingPathWithNewlineIsNil() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("new\nfile.txt", "staged\n")
            try await repository.git(["add", "new\nfile.txt"])
            let opened = try #require(try await repository.open())
            let path = RepoPath("new\nfile.txt")

            for form in [BlobForm.stored, .workingTree] {
                #expect(try await opened.readBlob(.head, path: path, form: form) == nil)
                #expect(try await opened.readBlob(.index, path: path, form: form) == Data("staged\n".utf8))
            }
        }
    }

    @Test func parsesCatFileOutput() throws {
        let id = String(repeating: "a", count: 40)
        let request = Array("HEAD:a.txt".utf8)
        #expect(try GitRepository.storedContent(of: Data("\(id) blob 3\nabc\n".utf8), requested: request) == Data("abc".utf8))
        #expect(try GitRepository.storedContent(of: Data("\(id) blob 0\n\n".utf8), requested: request) == Data())
        #expect(try GitRepository.storedContent(of: Data("HEAD:a b.txt missing\n".utf8), requested: Array("HEAD:a b.txt".utf8)) == nil)
        #expect(try GitRepository.storedContent(of: Data("HEAD:a\nb missing\n".utf8), requested: Array("HEAD:a\nb".utf8)) == nil)
        #expect(try GitRepository.storedContent(of: Data(":x ambiguous\n".utf8), requested: Array(":x".utf8)) == nil)
        // 内容が「 missing」で終わっても、見つからない応答とは読まない
        #expect(try GitRepository.storedContent(of: Data("\(id) blob 9\nx missing\n".utf8), requested: Array("x".utf8)) == Data("x missing".utf8))
        #expect(try GitRepository.storedContent(of: Data("\(id) tree 10\n0123456789\n".utf8), requested: request) == nil)
        #expect(try GitRepository.filteredContent(of: Data("\(id) blob 3\na\r\nb\r\n\n".utf8)) == Data("a\r\nb\r\n".utf8))
        #expect(try GitRepository.header(of: Data("\(id) blob\n".utf8), fieldCount: 2)?.1 == "blob")
        #expect(try GitRepository.header(of: Data("main:x ambiguous\n".utf8), fieldCount: 2) == nil)
        for broken in ["\(id) blob 5\nabc\n", "\(id) blob\nabc\n", "garbage\n", "\(id) blob 3"] {
            #expect(throws: GitError.self) { try GitRepository.storedContent(of: Data(broken.utf8), requested: request) }
        }
        #expect(throws: GitError.self) { try GitRepository.filteredContent(of: Data("\(id) blob 3\nabc".utf8)) }
        #expect(throws: GitError.self) { try GitRepository.header(of: Data("\(id) blob".utf8), fieldCount: 2) }
    }

    // MARK: 一覧

    @Test func listContainsTrackedAndUntrackedButNotIgnoredFiles() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitignore", "*.log\nbuild/\n")
            try repository.write("src/a.swift", "a\n")
            try await repository.git(["add", "."])
            try await repository.git(["commit", "-q", "-m", "files"])
            try repository.write("src/new.swift", "new\n")
            try repository.write("debug.log", "log\n")
            try repository.write("build/out.o", "o\n")
            try repository.write("README.md", "changed\n")
            let opened = try #require(try await repository.open())
            let files = Set(try await opened.listFiles())
            #expect(files == [
                RepoPath(".gitignore"), RepoPath("README.md"), RepoPath("src/a.swift"), RepoPath("src/new.swift"),
            ])
        }
    }

    /// サブモジュール（モード 160000）と未追跡のネストしたリポジトリはファイルでないので入れない。競合中のパスは 1 回（T41）
    @Test func listSkipsSubmodulesNestedRepositoriesAndDuplicateStages() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("a.txt", "a\n")
            let commit = try await repository.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
            try await repository.git(["update-index", "--add", "--cacheinfo", "160000,\(commit),vendor/sub"])
            let blob = try await repository.git(["hash-object", "-w", "--stdin"], input: Data("x\n".utf8))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var input = Data()
            for stage in 1...3 {
                input.append(Data("100644 \(blob) \(stage)\tconflict.txt".utf8))
                input.append(0)
            }
            try await repository.git(["update-index", "-z", "--index-info"], input: input)
            try repository.write("nested/inner.txt", "inner\n")
            try await repository.git(["init", "-q", "nested"])

            let opened = try #require(try await repository.open())
            let files = try await opened.listFiles()

            #expect(!files.contains(RepoPath("vendor/sub")))
            #expect(!files.contains(RepoPath("nested/")))
            #expect(!files.contains(RepoPath("nested/inner.txt")))
            #expect(files.filter { $0 == RepoPath("conflict.txt") }.count == 1)
            #expect(files.contains(RepoPath("a.txt")))
        }
    }
}
