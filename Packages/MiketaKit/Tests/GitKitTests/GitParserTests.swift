import Foundation
import GitKit
import Testing

/// git の出力のパーサのテスト（設計書 5.2、仕様 GIT-01、DF-17、T31）。
///
/// 固定例は `scripts/make-git-fixtures.sh` が実際の git で書き出したもの。
struct GitParserTests {
    static let directory = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appending(path: name))
    }

    static func status(_ name: String) throws -> RepositoryStatus {
        try GitParser.status(fixture(name))
    }

    static func tracked(_ status: RepositoryStatus, _ path: String) -> TrackedChange? {
        status.entries.lazy.compactMap { entry -> TrackedChange? in
            if case .tracked(let change) = entry, change.path == RepoPath(path) { change } else { nil }
        }.first
    }

    /// UTF-8 でないファイル名（固定例の「bad-\xff.txt」）
    static let invalidUTF8Path = RepoPath(bytes: Array("bad-".utf8) + [0xFF] + Array(".txt".utf8))

    // MARK: - status: 変更

    @Test func ordinaryChanges() throws {
        let status = try Self.status("status-changes.bin")
        #expect(status.branch.head == .branch("main"))
        #expect(status.branch.commit != nil)
        #expect(status.branch.upstream == nil)
        #expect(status.branch.aheadBehind == nil)
        #expect(!status.branch.upstreamGone)

        let expected: [(String, ChangeKind?, ChangeKind?)] = [
            ("modified.txt", nil, .modified),
            ("staged.txt", .modified, nil),
            ("both.txt", .modified, .modified),
            ("deleted.txt", nil, .deleted),
            ("staged-deleted.txt", .deleted, nil),
            ("added.txt", .added, nil),
            ("new-then-modified.txt", .added, .modified),
        ]
        for (path, staged, unstaged) in expected {
            let change = try #require(Self.tracked(status, path), "\(path)")
            #expect(change.staged == staged, "\(path)")
            #expect(change.unstaged == unstaged, "\(path)")
            #expect(change.originalPath == nil)
            #expect(change.submodule == nil)
        }
        let staged = try #require(Self.tracked(status, "staged.txt"))
        #expect(staged.headID != staged.indexID)
        let added = try #require(Self.tracked(status, "added.txt"))
        #expect(added.headID.isZero && added.headMode == .none && added.headMode.kind == nil)
        #expect(added.indexMode.kind == .regular)
    }

    @Test func renameAndCopy() throws {
        let status = try Self.status("status-changes.bin")
        let renamed = try #require(Self.tracked(status, "renamed-new.txt"))
        #expect(renamed.staged == .renamed)
        #expect(renamed.originalPath == RepoPath("renamed-old.txt"))
        #expect(renamed.similarity == 100)
        let copied = try #require(Self.tracked(status, "copy-dest.txt"))
        #expect(copied.staged == .copied)
        #expect(copied.originalPath == RepoPath("copy-source.txt"))
        // 元のパスを読んだ後も、次の項目を正しく読む
        #expect(Self.tracked(status, "copy-source.txt")?.staged == .modified)
    }

    @Test func modeAndTypeChanges() throws {
        let status = try Self.status("status-changes.bin")
        let mode = try #require(Self.tracked(status, "mode.sh"))
        #expect(mode.unstaged == .modified)
        #expect(mode.indexMode.kind == .regular)
        #expect(mode.worktreeMode.kind == .executable)
        #expect(mode.worktreeMode.description == "100755")
        let type = try #require(Self.tracked(status, "typechange.txt"))
        #expect(type.unstaged == .typeChanged)
        #expect(type.worktreeMode.kind == .symbolicLink)
    }

    @Test func submodule() throws {
        let status = try Self.status("status-changes.bin")
        let sub = try #require(Self.tracked(status, "sub"))
        #expect(sub.unstaged == .modified)
        #expect(sub.indexMode.kind == .submodule)
        #expect(sub.submodule == SubmoduleState(commitChanged: true, hasTrackedChanges: true, hasUntrackedChanges: true))
    }

    @Test func specialNames() throws {
        let status = try Self.status("status-changes.bin")
        #expect(Self.tracked(status, "space name.txt")?.unstaged == .modified)
        #expect(Self.tracked(status, "tab\there.txt")?.staged == .added)
        #expect(status.entries.contains(.untracked(RepoPath("new\nline.txt"))))
        // UTF-8 でないパスは、バイト列のまま持つ
        let invalid = try #require(status.entries.first { $0.path == Self.invalidUTF8Path })
        guard case .tracked(let change) = invalid else { Issue.record("追跡しているファイルではない"); return }
        #expect(change.staged == .added && change.unstaged == .deleted)
        #expect(!change.path.isValidUTF8)
        #expect(change.path.string == "bad-\u{FFFD}.txt")
    }

    @Test func untrackedAndIgnored() throws {
        let status = try Self.status("status-changes.bin")
        #expect(status.entries.contains(.untracked(RepoPath("untracked.txt"))))
        #expect(status.entries.contains(.untracked(RepoPath("dir/inner.txt"))))
        #expect(status.entries.contains(.ignored(RepoPath("debug.log"))))
        #expect(!status.entries.contains(.untracked(RepoPath("debug.log"))))
    }

    // MARK: - status: 競合

    @Test func allConflictKinds() throws {
        let status = try Self.status("status-conflicts.bin")
        var kinds: [String: ConflictKind] = [:]
        for entry in status.entries {
            guard case .conflict(let conflict) = entry else { Issue.record("競合でない項目 \(entry)"); continue }
            kinds[conflict.path.string] = conflict.kind
            #expect(conflict.stageModes.count == 3 && conflict.stageIDs.count == 3)
        }
        #expect(kinds == [
            "both-modified.txt": .bothModified,
            "both-added.txt": .bothAdded,
            "deleted-by-us.txt": .deletedByUs,
            "deleted-by-them.txt": .deletedByThem,
            "added-by-us.txt": .addedByUs,
            "added-by-them.txt": .addedByThem,
            "renamed-twice.txt": .bothDeleted,
        ])
        #expect(Set(kinds.values) == Set(ConflictKind.allCases))
        // 両方で足したファイルには共通の祖先がない
        let bothAdded = status.entries.compactMap { entry -> Conflict? in
            if case .conflict(let conflict) = entry, conflict.kind == .bothAdded { conflict } else { nil }
        }.first
        #expect(bothAdded?.stageModes.first == FileMode.none)
        #expect(bothAdded?.stageIDs.first?.isZero == true)
    }

    // MARK: - status: ブランチの見出し

    @Test func branchHeaders() throws {
        let initial = try Self.status("status-initial.bin").branch
        #expect(initial.head == .branch("main"))
        #expect(initial.commit == nil)

        let detached = try Self.status("status-detached.bin").branch
        #expect(detached.head == .detached)
        #expect(detached.commit != nil)

        let aheadBehind = try Self.status("status-ahead-behind.bin").branch
        #expect(aheadBehind.upstream == "origin/main")
        #expect(aheadBehind.aheadBehind == AheadBehind(ahead: 2, behind: 1))
        #expect(!aheadBehind.upstreamGone)

        let gone = try Self.status("status-upstream-gone.bin").branch
        #expect(gone.head == .branch("feature"))
        #expect(gone.upstream == "origin/feature")
        #expect(gone.aheadBehind == nil)
        #expect(gone.upstreamGone)
    }

    @Test func unknownHeadersAreSkipped() throws {
        let data = Data("# branch.oid (initial)\0# branch.head main\0# stash 3\0? a\0".utf8)
        #expect(try GitParser.status(data).entries == [.untracked(RepoPath("a"))])
    }

    // MARK: - ls-files

    @Test func indexEntriesWithStages() throws {
        let entries = try GitParser.indexEntries(Self.fixture("ls-files-stage-conflicts.bin"))
        let stages = Dictionary(grouping: entries, by: \.path.string).mapValues { $0.map(\.stage) }
        #expect(stages["both-modified.txt"] == [1, 2, 3])
        #expect(stages["both-added.txt"] == [2, 3])
        #expect(stages["deleted-by-us.txt"] == [1, 3])
        #expect(stages["deleted-by-them.txt"] == [1, 2])
        #expect(stages["renamed-twice.txt"] == [1])

        let normal = try GitParser.indexEntries(Self.fixture("ls-files-stage.bin"))
        #expect(normal.allSatisfy { $0.stage == 0 })
        #expect(normal.first { $0.path == RepoPath("sub") }?.mode.kind == .submodule)
        #expect(normal.contains { $0.path == Self.invalidUTF8Path })
        #expect(normal.contains { $0.path == RepoPath("tab\there.txt") })
        // git のインデックスはバイト列の順
        #expect(normal.map(\.path) == normal.map(\.path).sorted())
    }

    @Test func paths() throws {
        let paths = try GitParser.paths(Self.fixture("ls-files.bin"))
        let stage = try GitParser.indexEntries(Self.fixture("ls-files-stage.bin"))
        #expect(paths == stage.map(\.path))
        #expect(paths.contains(RepoPath("space name.txt")))
    }

    // MARK: - for-each-ref

    @Test func refFormatMatchesFixtures() throws {
        let format = try String(contentsOf: Self.directory.appending(path: "ref-format.txt"), encoding: .utf8)
        #expect(format == GitParser.refFormat)
    }

    @Test func refs() throws {
        let refs = try GitParser.refs(Self.fixture("refs.bin"))
        let byName = Dictionary(uniqueKeysWithValues: refs.map { ($0.name, $0) })

        let main = try #require(byName["refs/heads/main"])
        #expect(main.kind == .localBranch && main.shortName == "main")
        #expect(main.isHead)
        #expect(main.upstream == "refs/remotes/origin/main")
        #expect(main.tracking == .diverged(ahead: 2, behind: 1))

        let feature = try #require(byName["refs/heads/feature"])
        #expect(!feature.isHead)
        #expect(feature.tracking == .gone)

        let remote = try #require(byName["refs/remotes/origin/main"])
        #expect(remote.kind == .remoteBranch && remote.shortName == "origin/main")
        #expect(remote.upstream == nil && remote.tracking == nil)

        let originHead = try #require(byName["refs/remotes/origin/HEAD"])
        #expect(originHead.symbolicTarget == "refs/remotes/origin/main")

        let lightweight = try #require(byName["refs/tags/v1.0"])
        #expect(lightweight.kind == .tag && lightweight.shortName == "v1.0")
        #expect(lightweight.peeledTarget == nil)
        #expect(lightweight.target == main.target)
        let annotated = try #require(byName["refs/tags/v2.0"])
        #expect(annotated.target != main.target)
        #expect(annotated.peeledTarget == main.target)
    }

    @Test func trackingVariants() throws {
        let id = String(repeating: "a", count: 40)
        func tracking(_ text: String) throws -> Ref.Tracking? {
            let line = "refs/heads/x\0\(id)\0\0 \0\0refs/remotes/origin/x\0\(text)\n"
            return try GitParser.refs(Data(line.utf8)).first?.tracking
        }
        #expect(try tracking("") == .inSync)
        #expect(try tracking("ahead 3") == .diverged(ahead: 3, behind: 0))
        #expect(try tracking("behind 4") == .diverged(ahead: 0, behind: 4))
        #expect(throws: GitParseError.self) { try tracking("sideways 1") }
        #expect(Ref(name: "refs/stash", target: ObjectID(hex: id)!).kind == .other)
    }

    // MARK: - diff-tree

    @Test func treeChanges() throws {
        let changes = try GitParser.treeChanges(Self.fixture("diff-tree.bin"))
        let byPath = Dictionary(uniqueKeysWithValues: changes.map { ($0.newPath.string, $0) })
        #expect(byPath["add.txt"]?.kind == .added)
        #expect(byPath["add.txt"]?.oldID.isZero == true)
        #expect(byPath["delete.txt"]?.kind == .deleted)
        #expect(byPath["delete.txt"]?.newMode == FileMode.none)
        #expect(byPath["modify.txt"]?.kind == .modified)

        let renamed = try #require(byPath["renamed.txt"])
        #expect(renamed.kind == .renamed)
        #expect(renamed.oldPath == RepoPath("rename-me.txt"))
        #expect(renamed.similarity == 100)

        let mode = try #require(byPath["mode.sh"])
        #expect(mode.kind == .modified)
        #expect(mode.oldMode.kind == .regular && mode.newMode.kind == .executable)
        #expect(mode.oldID == mode.newID)

        let type = try #require(byPath["type.txt"])
        #expect(type.kind == .typeChanged)
        #expect(type.newMode.kind == .symbolicLink)

        #expect(byPath["link"]?.newMode.kind == .symbolicLink)
        let sub = try #require(byPath["sub"])
        #expect(sub.newMode.kind == .submodule && sub.oldID != sub.newID)

        #expect(changes.contains { $0.newPath == Self.invalidUTF8Path && $0.kind == .added })
    }

    @Test func copiesInTreeChanges() throws {
        let zero = String(repeating: "0", count: 40), id = String(repeating: "b", count: 40)
        let data = Data(":100644 100644 \(id) \(id) C075\0a.txt\0b.txt\0:100644 100644 \(zero) \(id) M\0c.txt\0".utf8)
        let changes = try GitParser.treeChanges(data)
        #expect(changes.count == 2)
        #expect(changes[0].kind == .copied && changes[0].similarity == 75)
        #expect(changes[0].oldPath == RepoPath("a.txt") && changes[0].newPath == RepoPath("b.txt"))
        #expect(changes[1].newPath == RepoPath("c.txt"))
    }

    @Test func sha256ObjectIDs() throws {
        let id = String(repeating: "c", count: 64)
        let data = Data("100644 \(id) 0\tfile\0".utf8)
        #expect(try GitParser.indexEntries(data).first?.id.hex == id)
        #expect(ObjectID(hex: String(repeating: "c", count: 41)) == nil)
        #expect(ObjectID(hex: String(repeating: "C", count: 40)) == nil)
    }

    // MARK: - LFS

    static let lfsOID = "4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393"

    @Test func lfsPointer() {
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(Self.lfsOID)\nsize 12345\n"
        #expect(GitParser.lfsPointer(Array(pointer.utf8)) == LFSPointer(oid: Self.lfsOID, size: 12345))
        // 知らない鍵があってもよい
        let extended = "version https://git-lfs.github.com/spec/v1\next-0-foo sha256:00\noid sha256:\(Self.lfsOID)\nsize 1\n"
        #expect(GitParser.lfsPointer(Array(extended.utf8))?.size == 1)
    }

    @Test(arguments: [
        "",
        "hello\n",
        "version https://git-lfs.github.com/spec/v1\nsize 1\n",
        "version https://git-lfs.github.com/spec/v1\noid sha256:\(lfsOID)\n",
        "version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 1\n",
        "version https://git-lfs.github.com/spec/v1\noid sha256:\(lfsOID)\nsize -1\n",
        "version https://git-lfs.github.com/spec/v1\noid sha256:\(lfsOID)\nsize 1",
        "version https://example.com/v1\noid sha256:\(lfsOID)\nsize 1\n",
    ])
    func notLFSPointer(_ text: String) {
        #expect(GitParser.lfsPointer(Array(text.utf8)) == nil)
        #expect(GitParser.lfsPointer([UInt8](repeating: 0x61, count: 2_000)) == nil)
    }

    // MARK: - 壊れた入力

    static let header = "# branch.oid (initial)\0# branch.head main\0"
    static let a40 = String(repeating: "a", count: 40)

    /// 壊れた status と、投げる理由に含まれる語
    static let brokenStatuses: [(String, String)] = [
        (header + "? a", "区切りで終わっていない"),
        (header + "x a\0", "知らない種類"),
        (header + "1 .M N...\0", "欄の数が足りない"),
        (header + "1 .Z N... 100644 100644 100644 \(a40) \(a40) f\0", "XY"),
        (header + "1 .M N... 100644 100644 100644 zz zz f\0", "オブジェクト ID"),
        (header + "1 .M X... 100644 100644 100644 \(a40) \(a40) f\0", "サブモジュール"),
        (header + "1 .M N... 1006449 100644 100644 \(a40) \(a40) f\0", "モード"),
        (header + "2 R. N... 100644 100644 100644 \(a40) \(a40) R100 new\0", "元のパス"),
        (header + "2 R. N... 100644 100644 100644 \(a40) \(a40) Q100 new\0old\0", "類似度"),
        (header + "u XY N... 100644 100644 100644 100644 \(a40) \(a40) \(a40) f\0", "競合の種類"),
        ("# branch.oid nothex\0# branch.head main\0", "コミットの ID"),
        (header + "# branch.ab 1 2\0", "上流との差"),
        ("? a\0", "ブランチの見出し"),
        (header + "?\0", "項目の形"),
        (header + "? \0", "パスがない"),
    ]

    @Test(arguments: brokenStatuses)
    func brokenStatusThrows(_ text: String, reason: String) {
        do {
            _ = try GitParser.status(Data(text.utf8))
            Issue.record("投げなかった")
        } catch {
            #expect(error.reason.contains(reason), "\(error.reason)")
        }
    }

    @Test func brokenInputsThrowForEveryParser() {
        let id = String(repeating: "a", count: 40)
        #expect(throws: GitParseError.self) { try GitParser.indexEntries(Data("100644 \(id) 0 file\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.indexEntries(Data("100644 \(id) 7\tfile\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.indexEntries(Data("100644 \(id) 0\t\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.paths(Data("a\0\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.refs(Data("refs/heads/x\0\(id)\n".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.refs(Data("refs/heads/x\0\(id)\0\0 \0\0\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.refs(Data("refs/heads/x\0\(id)\0\0 \0\0\0ahead 1\n".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.treeChanges(Data("\(id)\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.treeChanges(Data(":100644 100644 \(id) \(id) R100\0a\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.treeChanges(Data(":100644 100644 \(id) \(id) X\0a\0".utf8)) }
        #expect(throws: GitParseError.self) { try GitParser.treeChanges(Data(":100644 100644 \(id) \(id) M\0".utf8)) }
        // 空の出力は空の結果
        #expect((try? GitParser.paths(Data())) == [])
        #expect((try? GitParser.treeChanges(Data())) == [])
    }

    @Test func truncatedFixturesThrowWithoutCrashing() throws {
        // 固定例をあらゆる位置で切っても、クラッシュせずに結果かエラーを返す
        let parsers: [(String, (Data) throws -> Void)] = [
            ("status-changes.bin", { _ = try GitParser.status($0) }),
            ("status-conflicts.bin", { _ = try GitParser.status($0) }),
            ("ls-files-stage.bin", { _ = try GitParser.indexEntries($0) }),
            ("refs.bin", { _ = try GitParser.refs($0) }),
            ("diff-tree.bin", { _ = try GitParser.treeChanges($0) }),
        ]
        for (name, parse) in parsers {
            let data = try Self.fixture(name)
            for length in 0..<data.count {
                do { try parse(data.prefix(length)) } catch is GitParseError {} catch {
                    Issue.record("\(name) を \(length) バイトで切ると、別のエラー \(error)")
                }
            }
        }
    }
}
