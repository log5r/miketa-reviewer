import Foundation
import GitKit
import Testing
import WorkspaceKit

/// ファイルツリーの Git の状態とサブタイトル（T41。設計 2.5。仕様 FT-03、WS-03）
struct FileGitStatusTests {
    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!
    private static let commit = ObjectID(hex: "0123456789abcdef0123456789abcdef01234567")!
    private static let rootMapping = RepositoryPathMapping(
        workspaceRoot: URL(filePath: "/repo", directoryHint: .isDirectory),
        workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
    )!

    private static func tracked(_ path: String, staged: ChangeKind?, unstaged: ChangeKind?, from original: String? = nil) -> StatusEntry {
        .tracked(TrackedChange(
            path: RepoPath(path), originalPath: original.map(RepoPath.init), similarity: original == nil ? nil : 100,
            staged: staged, unstaged: unstaged,
            headMode: .regular, indexMode: .regular, worktreeMode: .regular, headID: zero, indexID: zero
        ))
    }

    private static func map(_ entries: [StatusEntry], mapping: RepositoryPathMapping = rootMapping) -> FileGitStatusMap {
        FileGitStatusMap(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: commit), entries: entries), mapping: mapping)
    }

    private static func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    private static func loaded(_ head: BranchStatus.Head, commit: ObjectID?) -> RepositoryState {
        .loaded(RepositorySnapshot(
            location: RepositoryLocation(
                workTree: URL(filePath: "/repo"), gitDirectory: URL(filePath: "/repo/.git"), commonGitDirectory: URL(filePath: "/repo/.git")
            ),
            mapping: rootMapping,
            status: RepositoryStatus(branch: BranchStatus(head: head, commit: commit), entries: [])
        ))
    }

    // MARK: - ファイルの状態

    /// 追跡中のファイルは HEAD と作業ツリーの比較で決める。削除、追加・名前変更・コピー（ステージ済み）、変更の順
    @Test func trackedStatusComparesHeadWithWorkingTree() {
        let map = Self.map([
            Self.tracked("m.txt", staged: nil, unstaged: .modified),
            Self.tracked("s.txt", staged: .modified, unstaged: nil),
            Self.tracked("t.txt", staged: nil, unstaged: .typeChanged),
            Self.tracked("a.txt", staged: .added, unstaged: .modified),
            Self.tracked("r.txt", staged: .renamed, unstaged: nil, from: "old.txt"),
            Self.tracked("c.txt", staged: .copied, unstaged: nil, from: "orig.txt"),
            Self.tracked("d.txt", staged: nil, unstaged: .deleted),
            Self.tracked("sd.txt", staged: .deleted, unstaged: nil),
            Self.tracked("ad.txt", staged: .added, unstaged: .deleted),
        ])

        #expect(map.status(of: Self.path("m.txt")) == .modified)
        #expect(map.status(of: Self.path("s.txt")) == .modified)
        #expect(map.status(of: Self.path("t.txt")) == .modified)
        #expect(map.status(of: Self.path("a.txt")) == .added)
        #expect(map.status(of: Self.path("r.txt")) == .renamed)
        #expect(map.status(of: Self.path("c.txt")) == .copied)
        #expect(map.status(of: Self.path("d.txt")) == .deleted)
        #expect(map.status(of: Self.path("sd.txt")) == .deleted)
        #expect(map.status(of: Self.path("ad.txt")) == .deleted)
        // 名前変更の元はツリーにないので持たない
        #expect(map.status(of: Self.path("old.txt")) == nil)
        #expect(map.status(of: Self.path("clean.txt")) == nil)
    }

    @Test func untrackedConflictAndIgnored() {
        let map = Self.map([
            .untracked(RepoPath("new.txt")),
            .conflict(Conflict(path: RepoPath("both.txt"), kind: .bothModified, stageModes: [], worktreeMode: .regular, stageIDs: [])),
            .ignored(RepoPath("debug.log")),
        ])

        #expect(map.status(of: Self.path("new.txt")) == .untracked)
        #expect(map.status(of: Self.path("both.txt")) == .conflicted)
        #expect(map.status(of: Self.path("debug.log")) == .ignored)
    }

    /// 末尾が / の項目（無視したディレクトリ、未追跡のネストしたリポジトリ）は、そのディレクトリと配下をその状態にする
    @Test func directoryEntriesCoverDescendants() {
        let map = Self.map([
            .ignored(RepoPath("build/")),
            .untracked(RepoPath("vendor/lib/")),
        ])

        #expect(map.status(of: Self.path("build")) == .ignored)
        #expect(map.status(of: Self.path("build/out/app.o")) == .ignored)
        #expect(map.status(of: Self.path("vendor/lib")) == .untracked)
        #expect(map.status(of: Self.path("vendor/lib/src/a.c")) == .untracked)
        #expect(map.status(of: Self.path("vendor")) == nil)
        #expect(map.status(of: Self.path("builder.txt")) == nil)
    }

    /// 無視したディレクトリそのものを開いたときは、配下がすべて無視になる
    @Test func ignoredWorkspaceRootCoversEverything() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/build", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        let map = Self.map([.ignored(RepoPath("build/"))], mapping: mapping)

        #expect(map.status(of: Self.path("app.o")) == .ignored)
        #expect(map.status(of: Self.path("out/lib.a")) == .ignored)
    }

    // MARK: - フォルダ

    /// 配下に変更があるフォルダは、すべての祖先が「変更を含む」。無視だけのフォルダは含まない
    @Test func foldersContainChangesOfDescendants() {
        let map = Self.map([
            Self.tracked("Sources/App/main.swift", staged: nil, unstaged: .modified),
            .untracked(RepoPath("Docs/new.md")),
            .ignored(RepoPath("Logs/debug.log")),
            .ignored(RepoPath("build/")),
        ])

        #expect(map.containsChanges(Self.path("Sources")))
        #expect(map.containsChanges(Self.path("Sources/App")))
        #expect(map.containsChanges(Self.path("Docs")))
        #expect(!map.containsChanges(Self.path("Logs")))
        #expect(!map.containsChanges(Self.path("Tests")))
        #expect(!map.containsChanges(Self.path("Sources/App/main.swift")))
    }

    /// サブフォルダを開いたときは、ワークスペースの中のパスに変える。外のパスは捨てる
    @Test func pathsAreMappedIntoWorkspace() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/app", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        let map = Self.map([
            Self.tracked("app/src/main.swift", staged: nil, unstaged: .modified),
            Self.tracked("README.md", staged: nil, unstaged: .modified),
        ], mapping: mapping)

        #expect(map.status(of: Self.path("src/main.swift")) == .modified)
        #expect(map.containsChanges(Self.path("src")))
        #expect(map.status(of: Self.path("README.md")) == nil)
    }

    /// 読み込み済みでなければ空
    @Test func emptyUnlessLoaded() {
        for state in [RepositoryState.unchecked, .restricted, .notRepository, .loading] {
            #expect(FileGitStatusMap(state: state) == .empty)
        }
    }

    // MARK: - サブタイトル（WS-03）

    @Test func branchDisplayName() {
        #expect(Self.loaded(.branch("feature/login"), commit: Self.commit).branchDisplayName == "feature/login")
        // 最初のコミットの前のブランチも名前を出す
        #expect(Self.loaded(.branch("main"), commit: nil).branchDisplayName == "main")
        #expect(Self.loaded(.detached, commit: Self.commit).branchDisplayName == "0123456")
        #expect(Self.loaded(.detached, commit: nil).branchDisplayName == nil)
        for state in [RepositoryState.unchecked, .restricted, .notRepository, .loading, .unavailable(RepositoryError.notAvailable)] {
            #expect(state.branchDisplayName == nil)
        }
    }
}
