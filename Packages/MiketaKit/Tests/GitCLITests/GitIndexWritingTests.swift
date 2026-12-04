import DiffCore
import Foundation
@testable import GitCLI
import GitKit
import ProcessKit
import Testing

/// インデックスへの書き込み（設計書 5.3、計画 2 の T35。仕様 GIT-02、DF-15、NFR-15 の 10.4 の表のケース）
struct GitIndexWritingTests {
    // MARK: - 手助け

    /// インデックス（作業ツリーの形）と作業ツリーの差分と、照合に使うインデックスの oid
    private func stagingDiff(
        _ git: GitRepository,
        _ repository: TemporaryRepository,
        _ path: String,
        unit: DiffText.LineBreakUnit = .byte
    ) async throws -> (FileDiff, ObjectID?) {
        let index = try await git.readBlob(.index, path: RepoPath(path), form: .workingTree) ?? Data()
        let worktree = (try? Data(contentsOf: repository.url.appending(path: path))) ?? Data()
        return (try await fileDiff(index, worktree, unit: unit), try await indexID(repository, path))
    }

    /// HEAD とインデックス（どちらも生の blob）の差分と、インデックスの oid
    private func unstagingDiff(_ git: GitRepository, _ repository: TemporaryRepository, _ path: String) async throws -> (FileDiff, ObjectID?) {
        let head = try await git.readBlob(.head, path: RepoPath(path), form: .stored) ?? Data()
        let index = try await git.readBlob(.index, path: RepoPath(path), form: .stored) ?? Data()
        return (try await fileDiff(head, index, unit: .byte), try await indexID(repository, path))
    }

    private func fileDiff(_ old: Data, _ new: Data, unit: DiffText.LineBreakUnit) async throws -> FileDiff {
        let old = DiffText(bytes: Array(old), unit: unit)
        let new = DiffText(bytes: Array(new), unit: unit)
        return FileDiff(old: old, new: new, lines: try await LineDiffer.diff(from: old, to: new))
    }

    /// `ls-files -s` の項目（段 0）
    private func indexEntry(_ repository: TemporaryRepository, _ path: String) async throws -> (mode: String, id: ObjectID)? {
        let line = try await repository.git(["ls-files", "-s", "--", path])
        let fields = line.split(separator: " ")
        guard fields.count >= 2, let id = ObjectID(hex: fields[1]) else { return nil }
        return (String(fields[0]), id)
    }

    private func indexID(_ repository: TemporaryRepository, _ path: String) async throws -> ObjectID? {
        try await indexEntry(repository, path)?.id
    }

    /// インデックスの生の blob
    private func storedIndex(_ repository: TemporaryRepository, _ path: String) async throws -> Data {
        let result = try await repository.gitResult(["cat-file", "blob", ":\(path)"])
        #expect(result.isSuccess)
        return result.standardOutput
    }

    private func storedIndexText(_ repository: TemporaryRepository, _ path: String) async throws -> String {
        String(decoding: try await storedIndex(repository, path), as: UTF8.self)
    }

    /// `diff --cached --name-status` の行
    private func cachedChanges(_ repository: TemporaryRepository) async throws -> [String] {
        try await repository.git(["diff", "--cached", "--name-status", "-M"]).split(separator: "\n").map(String.init)
    }

    private func commitAll(_ repository: TemporaryRepository, _ message: String = "commit") async throws {
        try await repository.git(["add", "--all"])
        try await repository.git(["commit", "-q", "-m", message])
    }

    // MARK: - 仕様 10.4 の表のケース

    /// 末尾に改行がない行を文脈に残して、後続の追加だけをステージする（パッチ方式では「a\nbc\n」に壊れた）
    @Test func keepsLineWithoutBreakAndStagesLaterAddition() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("f.txt", "a\nb")
            try await commitAll(repository)
            try repository.write("f.txt", "a\nb\nc\n")
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "f.txt")
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [2]))
            try await git.writeIndexEntry(entry, path: RepoPath("f.txt"), expected: expected)

            #expect(try await storedIndexText(repository, "f.txt") == "a\nb\nc\n")
        }
    }

    /// ユーザー設定 `apply.whitespace=fix` があっても、行末の空白を保つ
    @Test func keepsTrailingWhitespaceWithApplyWhitespaceFix() async throws {
        try await TemporaryRepository.with { repository in
            try await repository.git(["config", "apply.whitespace", "fix"])
            try repository.write("f.txt", "a\n")
            try await commitAll(repository)
            try repository.write("f.txt", "a\nb  \nc\t\n")
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "f.txt")
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [1]))
            try await git.writeIndexEntry(entry, path: RepoPath("f.txt"), expected: expected)

            #expect(try await storedIndexText(repository, "f.txt") == "a\nb  \n")
        }
    }

    /// 新規ファイル（未追跡）の一部をステージする。インデックスに項目がないので `expected` は nil
    @Test func stagesPartOfNewFile() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("new.txt", "x\ny\nz\n")
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "new.txt")
            #expect(expected == nil)
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [1]))
            try await git.writeIndexEntry(entry, path: RepoPath("new.txt"), expected: nil)

            #expect(try await storedIndexText(repository, "new.txt") == "y\n")
            #expect(try await indexEntry(repository, "new.txt")?.mode == "100644")
            #expect(try await cachedChanges(repository) == ["A\tnew.txt"])
        }
    }

    /// intent-to-add の項目にも書ける。状態では oid が 0 なので、`expected` は nil で渡す（設計書 5.3）
    @Test func stagesPartOfIntentToAddFile() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("new.txt", "x\ny\nz\n")
            try await repository.git(["add", "-N", "new.txt"])
            let git = try #require(try await repository.open())
            let status = try await git.status(includeIgnored: false)
            guard case .tracked(let change) = status.entries.first(where: { $0.path == RepoPath("new.txt") }) else {
                Issue.record("intent-to-add の項目が状態に出ない")
                return
            }
            #expect(change.indexID.isZero)

            let (diff, _) = try await stagingDiff(git, repository, "new.txt")
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [0, 2]))
            try await git.writeIndexEntry(entry, path: RepoPath("new.txt"), expected: nil)

            #expect(try await storedIndexText(repository, "new.txt") == "x\nz\n")
        }
    }

    /// 作業ツリーで消したファイルの、一部の行の削除だけをステージする
    @Test func stagesPartOfDeletedFile() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("gone.txt", "x\ny\nz\n")
            try await commitAll(repository)
            try FileManager.default.removeItem(at: repository.url.appending(path: "gone.txt"))
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "gone.txt")
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(old: [1]))
            try await git.writeIndexEntry(entry, path: RepoPath("gone.txt"), expected: expected)

            #expect(try await storedIndexText(repository, "gone.txt") == "x\nz\n")
            #expect(try await indexEntry(repository, "gone.txt")?.mode == "100644")
        }
    }

    /// `core.autocrlf=true` の CRLF のファイル。作業ツリーの形で計算し、`--path` で LF に戻して書く
    @Test func autocrlfFile() async throws {
        try await TemporaryRepository.with { repository in
            try await repository.git(["config", "core.autocrlf", "true"])
            try repository.write("f.txt", "a\r\nb\r\nc\r\n")
            try await commitAll(repository)
            #expect(try await storedIndexText(repository, "f.txt") == "a\nb\nc\n")
            try repository.write("f.txt", "A\r\nb\r\nC\r\n")
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "f.txt")
            #expect(diff.old.bytes == Array("a\r\nb\r\nc\r\n".utf8))
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.suffix(1)))
            try await git.writeIndexEntry(entry, path: RepoPath("f.txt"), expected: expected)

            #expect(try await storedIndexText(repository, "f.txt") == "a\nb\nC\n")
        }
    }

    /// `working-tree-encoding=UTF-16LE` のファイル。作業ツリーの UTF-16 で計算し、UTF-8 にして書く
    @Test func workingTreeEncodingFile() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitattributes", "*.txt text working-tree-encoding=UTF-16LE eol=lf\n")
            try repository.write("f.txt", try #require("あ\nい\nう\n".data(using: .utf16LittleEndian)))
            try await commitAll(repository)
            #expect(try await storedIndexText(repository, "f.txt") == "あ\nい\nう\n")
            try repository.write("f.txt", try #require("ア\nい\nウ\n".data(using: .utf16LittleEndian)))
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "f.txt", unit: .utf16LittleEndian)
            #expect(diff.lines.changes.count == 2)
            let entry = IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.prefix(1)))
            try await git.writeIndexEntry(entry, path: RepoPath("f.txt"), expected: expected)

            #expect(try await storedIndexText(repository, "f.txt") == "ア\nい\nう\n")
        }
    }

    /// 実行ビットを保つ。新規のファイルは作業ツリーの実行ビットに従う
    @Test func keepsExecutableBit() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("run.sh", "a\nb\n")
            chmod(repository.url.appending(path: "run.sh").path(percentEncoded: false), 0o755)
            try await commitAll(repository)
            #expect(try await indexEntry(repository, "run.sh")?.mode == "100755")
            try repository.write("run.sh", "A\nb\nC\n")
            try repository.write("new.sh", "x\ny\n")
            chmod(repository.url.appending(path: "new.sh").path(percentEncoded: false), 0o755)
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "run.sh")
            try await git.writeIndexEntry(
                IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.prefix(1))),
                path: RepoPath("run.sh"), expected: expected
            )
            let (newDiff, _) = try await stagingDiff(git, repository, "new.sh")
            try await git.writeIndexEntry(
                IndexEdit.stage(newDiff, selection: IndexEdit.Selection(new: [0])),
                path: RepoPath("new.sh"), expected: nil
            )

            #expect(try await indexEntry(repository, "run.sh")?.mode == "100755")
            #expect(try await storedIndexText(repository, "run.sh") == "A\nb\n")
            #expect(try await indexEntry(repository, "new.sh")?.mode == "100755")
        }
    }

    /// 最初のコミットの前のリポジトリ。選択単位のステージと、ファイル単位のステージ・アンステージ
    @Test func repositoryBeforeFirstCommit() async throws {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            try repository.write("f.txt", "x\ny\n")
            try repository.write("g.txt", "g\n")
            let git = try #require(try await repository.open())
            #expect(try await git.hasHeadCommit() == false)

            let (diff, _) = try await stagingDiff(git, repository, "f.txt")
            try await git.writeIndexEntry(
                IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [1])),
                path: RepoPath("f.txt"), expected: nil
            )
            #expect(try await storedIndexText(repository, "f.txt") == "y\n")

            try await git.stage([RepoPath("g.txt")])
            #expect(try await indexEntry(repository, "g.txt") != nil)
            try await git.unstage([RepoPath("f.txt"), RepoPath("g.txt")])
            #expect(try await indexEntry(repository, "f.txt") == nil)
            #expect(try await indexEntry(repository, "g.txt") == nil)
            // 作業ツリーのファイルは残る
            #expect(FileManager.default.fileExists(atPath: repository.url.appending(path: "f.txt").path(percentEncoded: false)))
        }
    }

    /// 照合と書き込みの間にインデックスが変わったら、書かずに `indexChanged`
    @Test func changedIndexIsNotOverwritten() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("f.txt", "a\nb\n")
            try await commitAll(repository)
            try repository.write("f.txt", "A\nb\nC\n")
            let git = try #require(try await repository.open())
            let (diff, expected) = try await stagingDiff(git, repository, "f.txt")

            // 計算の後に、ほかのプロセスがステージした
            try await repository.git(["add", "f.txt"])
            let error = await #expect(throws: GitIndexError.self) {
                try await git.writeIndexEntry(
                    IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [0])),
                    path: RepoPath("f.txt"), expected: expected
                )
            }
            #expect(error == .indexChanged(RepoPath("f.txt")))
            #expect(try await storedIndexText(repository, "f.txt") == "A\nb\nC\n")

            // 新規のつもりで計算したが、ほかで追加された
            try repository.write("new.txt", "n\n")
            try await repository.git(["add", "new.txt"])
            let newError = await #expect(throws: GitIndexError.self) {
                try await git.writeIndexEntry(IndexEdit.Result(bytes: Array("m\n".utf8), origin: .workingTree), path: RepoPath("new.txt"), expected: nil)
            }
            #expect(newError == .indexChanged(RepoPath("new.txt")))
        }
    }

    /// 照合だけ（T46 の選択単位の破棄）は、書き込みと同じ規則で通すか断るかを決め、インデックスを変えない
    @Test func checkIndexEntryMatchesLikeWriting() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("f.txt", "a\n")
            try await commitAll(repository)
            try repository.write("f.txt", "b\n")
            try repository.write("new.txt", "n\n")
            try repository.write("intent.txt", "i\n")
            try await repository.git(["add", "-N", "intent.txt"])
            let git = try #require(try await repository.open())
            let expected = try await indexID(repository, "f.txt")

            // 計算したときのまま
            try await git.checkIndexEntry(RepoPath("f.txt"), expected: expected)
            try await git.checkIndexEntry(RepoPath("new.txt"), expected: nil)
            try await git.checkIndexEntry(RepoPath("intent.txt"), expected: nil)
            #expect(try await indexID(repository, "f.txt") == expected)

            // 計算の後に、ほかのプロセスがステージした
            try await repository.git(["add", "f.txt", "new.txt"])
            let changed = await #expect(throws: GitIndexError.self) {
                try await git.checkIndexEntry(RepoPath("f.txt"), expected: expected)
            }
            #expect(changed == .indexChanged(RepoPath("f.txt")))
            let added = await #expect(throws: GitIndexError.self) {
                try await git.checkIndexEntry(RepoPath("new.txt"), expected: nil)
            }
            #expect(added == .indexChanged(RepoPath("new.txt")))
        }
    }

    /// 2 回に分けたステージが、1 回と同じインデックスになる（実際の git で）
    @Test func stagingInTwoStepsEqualsOneStep() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("f.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n")
            try await commitAll(repository)
            try repository.write("f.txt", "one\n2\n3\n4\n5\n6\nseven\n8\n9\n10\n11\ntwelve\n13\n")
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "f.txt")
            #expect(diff.lines.changes.count == 3)
            let both = IndexEdit.Selection(changes: [diff.lines.changes[0], diff.lines.changes[2]])
            try await git.writeIndexEntry(IndexEdit.stage(diff, selection: both), path: RepoPath("f.txt"), expected: expected)
            let once = try #require(try await indexID(repository, "f.txt"))

            try await repository.git(["reset", "-q"])
            for index in [2, 0] {
                let (current, currentID) = try await stagingDiff(git, repository, "f.txt")
                // 前の段でステージした変更は、差分から消えている
                let change = try #require(current.lines.changes.first { change in
                    let line = current.new.bytes(ofLine: change.new.lowerBound)
                    return String(decoding: line, as: UTF8.self) == (index == 0 ? "one\n" : "twelve\n")
                })
                try await git.writeIndexEntry(
                    IndexEdit.stage(current, selection: IndexEdit.Selection(changes: [change])),
                    path: RepoPath("f.txt"), expected: currentID
                )
            }
            #expect(try await indexID(repository, "f.txt") == once)
        }
    }

    /// 選択単位のアンステージ。HEAD とインデックスの生の blob で計算し、変換を通さずに書く
    @Test func unstagesSelectedLines() async throws {
        try await TemporaryRepository.with { repository in
            try await repository.git(["config", "core.autocrlf", "true"])
            try repository.write("f.txt", "a\r\nb\r\nc\r\n")
            try await commitAll(repository)
            try repository.write("f.txt", "A\r\nb\r\nC\r\n")
            try await repository.git(["add", "f.txt"])
            let git = try #require(try await repository.open())

            let (diff, expected) = try await unstagingDiff(git, repository, "f.txt")
            #expect(diff.new.bytes == Array("A\nb\nC\n".utf8))
            let entry = IndexEdit.unstage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.suffix(1)))
            #expect(entry.origin == .repository)
            try await git.writeIndexEntry(entry, path: RepoPath("f.txt"), expected: expected)

            #expect(try await storedIndexText(repository, "f.txt") == "A\nb\nc\n")
        }
    }

    // MARK: - ファイル単位（仕様 GIT-02）

    @Test func stagesAndUnstagesWholeFiles() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("old name.txt", "same\ncontent\nhere\n")
            try repository.write("binary.bin", Data([0, 1, 2, 3, 0xFF]))
            try repository.write("mode.sh", "echo\n")
            try repository.write("deleted.txt", "bye\n")
            try await commitAll(repository)

            // 名前変更、バイナリ、モード、削除、新規
            try FileManager.default.moveItem(
                at: repository.url.appending(path: "old name.txt"),
                to: repository.url.appending(path: "new name.txt")
            )
            try repository.write("binary.bin", Data([0, 1, 2, 3, 0xFE]))
            chmod(repository.url.appending(path: "mode.sh").path(percentEncoded: false), 0o755)
            try FileManager.default.removeItem(at: repository.url.appending(path: "deleted.txt"))
            try repository.write("added.txt", "new\n")
            let git = try #require(try await repository.open())
            let paths = ["old name.txt", "new name.txt", "binary.bin", "mode.sh", "deleted.txt", "added.txt"].map(RepoPath.init)

            try await git.stage(paths)
            #expect(Set(try await cachedChanges(repository)) == [
                "R100\told name.txt\tnew name.txt", "M\tbinary.bin", "M\tmode.sh", "D\tdeleted.txt", "A\tadded.txt",
            ])

            try await git.unstage(paths)
            #expect(try await cachedChanges(repository) == [])
            // 作業ツリーはそのまま
            #expect(FileManager.default.fileExists(atPath: repository.url.appending(path: "new name.txt").path(percentEncoded: false)))
            #expect(FileManager.default.fileExists(atPath: repository.url.appending(path: "added.txt").path(percentEncoded: false)))
        }
    }

    /// パスは標準入力で渡し、文字どおりに扱うので、UTF-8 でない名前やパス指定の特殊文字もそのまま扱える。
    ///
    /// APFS は UTF-8 でない名前のファイルを作れないので、その名前はインデックスに直接入れてコミットし、
    /// 作業ツリーにない（削除した）ファイルとして扱う
    @Test func fileLevelOperationsTakeAnyPath() async throws {
        try await TemporaryRepository.with { repository in
            let raw: [UInt8] = Array("raw-".utf8) + [0xFF, 0xFE] + Array(".txt".utf8)
            let blob = try await repository.git(["hash-object", "-w", "--stdin"], input: Data("raw\n".utf8))
                .trimmingCharacters(in: .newlines)
            try await repository.git(["update-index", "--add", "-z", "--index-info"],
                                     input: Data(Array("100644 \(blob)\t".utf8) + raw + [0]))
            try await repository.git(["commit", "-q", "-m", "raw"])
            try repository.write("*.txt", "star\n")
            try repository.write(":(glob)x", "magic\n")
            // パス指定として解釈されれば `*.txt` に一致してしまうファイル
            try repository.write("other.txt", "other\n")
            let git = try #require(try await repository.open())
            let paths = [RepoPath(bytes: raw), RepoPath("*.txt"), RepoPath(":(glob)x")]

            try await git.stage(paths)
            #expect(Set(try await indexPaths(repository)) == [RepoPath("README.md"), RepoPath("*.txt"), RepoPath(":(glob)x")])

            try await git.unstage(paths)
            #expect(Set(try await indexPaths(repository)) == [RepoPath("README.md"), RepoPath(bytes: raw)])
        }
    }

    private func indexPaths(_ repository: TemporaryRepository) async throws -> [RepoPath] {
        try GitParser.indexEntries(try await repository.gitResult(["ls-files", "-s", "-z"]).standardOutput).map(\.path)
    }

    // MARK: - 選択単位を許さない種類（計画 2 の D6）

    @Test func lineEditingSupportByKind() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write(".gitattributes", "*.secret filter=crypt\n")
            try await repository.git(["config", "filter.crypt.clean", "cat"])
            try await repository.git(["config", "filter.crypt.smudge", "cat"])
            try repository.write("plain.txt", "p\n")
            try repository.write("key.secret", "k\n")
            try FileManager.default.createSymbolicLink(
                atPath: repository.url.appending(path: "link").path(percentEncoded: false),
                withDestinationPath: "plain.txt"
            )
            try await commitAll(repository)
            try FileManager.default.createSymbolicLink(
                atPath: repository.url.appending(path: "new-link").path(percentEncoded: false),
                withDestinationPath: "plain.txt"
            )
            // サブモジュール（gitlink の項目）
            let head = try await repository.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
            try await repository.git(["update-index", "--add", "--cacheinfo", "160000,\(head),sub"])
            let git = try #require(try await repository.open())

            #expect(try await git.lineEditingSupport(for: RepoPath("plain.txt")) == .supported)
            #expect(try await git.lineEditingSupport(for: RepoPath("untracked.txt")) == .supported)
            #expect(try await git.lineEditingSupport(for: RepoPath("key.secret")) == .unsupported(.filter("crypt")))
            #expect(try await git.lineEditingSupport(for: RepoPath("link")) == .unsupported(.symbolicLink))
            #expect(try await git.lineEditingSupport(for: RepoPath("new-link")) == .unsupported(.symbolicLink))
            #expect(try await git.lineEditingSupport(for: RepoPath("sub")) == .unsupported(.submodule))
            #expect(try await git.lineEditingSupport(for: RepoPath(bytes: [0x61, 0xFF])) == .unsupported(.pathNotUTF8))

            // 書き込みも同じ判定で断る
            try repository.write("key.secret", "k\nmore\n")
            let (diff, expected) = try await stagingDiff(git, repository, "key.secret")
            let error = await #expect(throws: GitIndexError.self) {
                try await git.writeIndexEntry(IndexEdit.stage(diff, selection: IndexEdit.Selection(new: [1])),
                                              path: RepoPath("key.secret"), expected: expected)
            }
            #expect(error == .lineEditingUnsupported(RepoPath("key.secret"), .filter("crypt")))
            #expect(try await storedIndexText(repository, "key.secret") == "k\n")
        }
    }

    @Test func conflictedPathIsUnsupported() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("f.txt", "base\n")
            try await commitAll(repository)
            try await repository.git(["checkout", "-q", "-b", "other"])
            try repository.write("f.txt", "other\n")
            try await commitAll(repository)
            try await repository.git(["checkout", "-q", "main"])
            try repository.write("f.txt", "main\n")
            try await commitAll(repository)
            let merge = try await repository.gitResult(["merge", "-q", "other"])
            #expect(!merge.isSuccess)
            let git = try #require(try await repository.open())

            #expect(try await git.lineEditingSupport(for: RepoPath("f.txt")) == .unsupported(.conflict))
            let error = await #expect(throws: GitIndexError.self) {
                try await git.writeIndexEntry(IndexEdit.Result(bytes: Array("x\n".utf8), origin: .workingTree),
                                              path: RepoPath("f.txt"), expected: nil)
            }
            #expect(error == .lineEditingUnsupported(RepoPath("f.txt"), .conflict))
        }
    }

    /// sparse index のリポジトリでも、畳まれていないパスには書ける
    @Test func sparseIndexRepository() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("in/a.txt", "a\nb\n")
            try repository.write("out/z.txt", "z\n")
            try await commitAll(repository)
            try await repository.git(["sparse-checkout", "set", "--cone", "--sparse-index", "in"])
            #expect(!FileManager.default.fileExists(atPath: repository.url.appending(path: "out/z.txt").path(percentEncoded: false)))
            try repository.write("in/a.txt", "A\nb\nc\n")
            let git = try #require(try await repository.open())

            let (diff, expected) = try await stagingDiff(git, repository, "in/a.txt")
            try await git.writeIndexEntry(
                IndexEdit.stage(diff, selection: IndexEdit.Selection(changes: diff.lines.changes.prefix(1))),
                path: RepoPath("in/a.txt"), expected: expected
            )

            #expect(try await storedIndexText(repository, "in/a.txt") == "A\nb\n")
            #expect(try await repository.gitResult(["status", "--porcelain"]).isSuccess)
            #expect(try await cachedChanges(repository) == ["M\tin/a.txt"])
        }
    }

    // MARK: - 書き込みの順番

    /// 選択単位の書き込みの間は、同じ executor のほかの書き込みが入らない
    @Test func writeScopeHoldsTheWriteTurn() async throws {
        try await TemporaryRepository.with { repository in
            let executor = repository.makeExecutor()
            let order = Recorder<String>()
            let gate = Gate()
            let held = Task {
                try await executor.withWriteAccess { scope in
                    order.append("scope-start")
                    try await gate.wait()
                    _ = try await scope.run(GitCommand(["update-index", "--refresh"], access: .write, acceptedExitCodes: [0, 1]))
                    order.append("scope-end")
                }
            }
            try await eventually { order.values.contains("scope-start") }
            let other = Task {
                _ = try await executor.run(GitCommand(["update-index", "--refresh"], access: .write, acceptedExitCodes: [0, 1]))
                order.append("other")
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(order.values == ["scope-start"])
            gate.open()
            try await held.value
            try await other.value
            #expect(order.values == ["scope-start", "scope-end", "other"])
        }
    }
}
