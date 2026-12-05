import DiffCore
import Foundation
import GitKit
import Testing
@testable import WorkspaceKit

/// 「変更」ナビゲータの一覧と操作の対象（T40。設計 2.3。仕様 GIT-01、GIT-02、GIT-03）
struct ChangeListTests {
    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!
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

    private static func conflict(_ path: String, _ kind: ConflictKind = .bothModified) -> StatusEntry {
        .conflict(Conflict(path: RepoPath(path), kind: kind, stageModes: [], worktreeMode: .regular, stageIDs: []))
    }

    private static func list(_ entries: [StatusEntry], mapping: RepositoryPathMapping = rootMapping) -> ChangeList {
        ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: zero), entries: entries), mapping: mapping)
    }

    private static func item(_ list: ChangeList, _ group: ChangeGroup, _ path: String) -> ChangeItem? {
        list.groups.first { $0.group == group }?.items.first { $0.path == RepoPath(path) }
    }

    // MARK: - 振り分け

    /// グループは競合、ステージ済み、未ステージ、未追跡の順。空のグループは出さない。無視は出さない。中はパスの順
    @Test func groupsInDisplayOrder() {
        let list = Self.list([
            .untracked(RepoPath("z-new.txt")),
            Self.tracked("b.txt", staged: nil, unstaged: .modified),
            Self.tracked("a.txt", staged: nil, unstaged: .deleted),
            .ignored(RepoPath("build/")),
            Self.conflict("c.txt"),
        ])

        #expect(list.groups.map(\.group) == [.conflicted, .unstaged, .untracked])
        #expect(list.groups[1].items.map(\.path.string) == ["a.txt", "b.txt"])
        #expect(list.groups[1].items.map(\.kind) == [.deleted, .modified])
        #expect(Self.item(list, .conflicted, "c.txt")?.kind == .conflict(.bothModified))
        #expect(Self.item(list, .untracked, "z-new.txt")?.kind == .untracked)
        #expect(Self.list([.ignored(RepoPath("x.log"))]).isEmpty)
    }

    /// ステージ済みと未ステージの両方の変化があるファイルは、両方に出る
    @Test func partiallyStagedFileAppearsInBothGroups() {
        let list = Self.list([Self.tracked("a.txt", staged: .added, unstaged: .modified)])

        #expect(Self.item(list, .staged, "a.txt")?.kind == .added)
        #expect(Self.item(list, .unstaged, "a.txt")?.kind == .modified)
        #expect(Self.item(list, .staged, "a.txt")?.id != Self.item(list, .unstaged, "a.txt")?.id)
    }

    /// 名前変更は元と先のパスを持つ。元は名前変更の側にだけ付ける
    @Test func renameKeepsBothPaths() {
        let list = Self.list([Self.tracked("new.txt", staged: .renamed, unstaged: .modified, from: "old.txt")])

        let staged = try! #require(Self.item(list, .staged, "new.txt"))
        #expect(staged.kind == .renamed)
        #expect(staged.originalPath == RepoPath("old.txt"))
        #expect(Self.item(list, .unstaged, "new.txt")?.originalPath == nil)
    }

    /// サブフォルダを開いたときは、ワークスペースの外の項目もリポジトリのパスで出す（ワークスペースのパスは nil）
    @Test func pathsOutsideWorkspaceHaveNoWorkspacePath() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/app", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        let list = Self.list([
            Self.tracked("app/main.swift", staged: nil, unstaged: .modified),
            Self.tracked("README.md", staged: nil, unstaged: .modified),
        ], mapping: mapping)

        #expect(Self.item(list, .unstaged, "app/main.swift")?.workspacePath == WorkspacePath("main.swift"))
        #expect(Self.item(list, .unstaged, "README.md")?.workspacePath == nil)
    }

    // MARK: - 操作の対象

    @Test func actionTargetsByGroup() {
        let list = Self.list([
            Self.conflict("c.txt"),
            Self.tracked("s.txt", staged: .modified, unstaged: nil),
            Self.tracked("u.txt", staged: nil, unstaged: .modified),
            .untracked(RepoPath("n.txt")),
        ])
        let conflicted = try! #require(Self.item(list, .conflicted, "c.txt"))
        let staged = try! #require(Self.item(list, .staged, "s.txt"))
        let unstaged = try! #require(Self.item(list, .unstaged, "u.txt"))
        let untracked = try! #require(Self.item(list, .untracked, "n.txt"))

        #expect(ChangeAction.stage.targets(in: [conflicted, staged, unstaged, untracked]) == [conflicted, unstaged, untracked])
        #expect(ChangeAction.unstage.targets(in: [conflicted, staged, unstaged, untracked]) == [staged])
        // 破棄はステージ済みの変更を戻さない（H1）。競合も対象にしない
        #expect(ChangeAction.discard.targets(in: [conflicted, staged, unstaged, untracked]) == [unstaged, untracked])

        #expect(!ChangeAction.discard.isAvailable(for: [staged]))
        #expect(!ChangeAction.discard.isAvailable(for: [conflicted]))
        #expect(!ChangeAction.unstage.isAvailable(for: [unstaged, untracked]))
        #expect(!ChangeAction.stage.isAvailable(for: [staged]))
        #expect(ChangeAction.allCases.allSatisfy { !$0.isAvailable(for: []) })
    }

    /// ステージとアンステージのパスは、名前変更の元を含め、重複を除く
    @Test func pathsIncludeRenameSources() {
        let list = Self.list([Self.tracked("new.txt", staged: .renamed, unstaged: .modified, from: "old.txt")])
        let staged = try! #require(Self.item(list, .staged, "new.txt"))
        let unstaged = try! #require(Self.item(list, .unstaged, "new.txt"))

        #expect(ChangeAction.paths(of: [staged]) == [RepoPath("old.txt"), RepoPath("new.txt")])
        #expect(ChangeAction.paths(of: [staged, unstaged]) == [RepoPath("old.txt"), RepoPath("new.txt")])
    }

    /// コピーの元は含めない（元にある別のステージ済みの変更をアンステージしない）
    @Test func pathsExcludeCopySources() {
        let list = Self.list([
            Self.tracked("copy.txt", staged: .copied, unstaged: nil, from: "source.txt"),
            Self.tracked("source.txt", staged: .modified, unstaged: nil),
        ])
        let copy = try! #require(Self.item(list, .staged, "copy.txt"))

        #expect(copy.originalPath == RepoPath("source.txt"))
        #expect(ChangeAction.paths(of: [copy]) == [RepoPath("copy.txt")])
    }

    /// 破棄の項目は、未追跡ならゴミ箱へ、未ステージならインデックスの内容へ
    @Test func discardItems() {
        let list = Self.list([
            Self.tracked("s.txt", staged: .modified, unstaged: nil),
            Self.tracked("u.txt", staged: .modified, unstaged: .modified),
            .untracked(RepoPath("n.txt")),
        ])
        let items = list.groups.flatMap(\.items)

        let discard = ChangeAction.discardItems(of: items)

        #expect(discard.count == 2)
        guard case .trackedFile(let tracked) = discard[0], case .untrackedFile(let untracked, nil) = discard[1] else {
            Issue.record("unexpected items: \(discard)")
            return
        }
        #expect(tracked == RepoPath("u.txt"))
        #expect(untracked == RepoPath("n.txt"))
    }

    // MARK: - 次・前のファイル（T45。DF-06）

    /// ナビゲータの並び（競合、ステージ済み、未ステージ、未追跡）でたどる。同じパスは比較対象の既定でどちらの項目かを決める
    @Test func adjacentItemsFollowNavigatorOrder() throws {
        let list = Self.list([
            Self.tracked("a.txt", staged: .modified, unstaged: .modified),
            Self.tracked("b.txt", staged: nil, unstaged: .modified),
            .untracked(RepoPath("c.txt")),
        ])
        let a = DiffTabLocation.workspace(try #require(WorkspacePath("a.txt")))
        let b = DiffTabLocation.workspace(try #require(WorkspacePath("b.txt")))
        #expect(list.navigableItems.map(\.id) == [
            ChangeItem.ID(group: .staged, path: RepoPath("a.txt")),
            ChangeItem.ID(group: .unstaged, path: RepoPath("a.txt")),
            ChangeItem.ID(group: .unstaged, path: RepoPath("b.txt")),
            ChangeItem.ID(group: .untracked, path: RepoPath("c.txt")),
        ])

        // ステージ済みの a（インデックスと HEAD）の次は未ステージの a、未ステージの a の次は b
        let next = list.item(adjacentTo: a, comparison: .indexToHead, direction: .next)
        #expect(next?.id == ChangeItem.ID(group: .unstaged, path: RepoPath("a.txt")))
        #expect(list.item(adjacentTo: a, comparison: .workingTreeToIndex, direction: .next)?.path == RepoPath("b.txt"))
        #expect(list.item(adjacentTo: b, comparison: .workingTreeToIndex, direction: .previous)?.id
            == ChangeItem.ID(group: .unstaged, path: RepoPath("a.txt")))
        // 既定でない比較対象（作業ツリーと HEAD）は、同じパスの最初の項目を今の項目にする
        #expect(list.item(adjacentTo: a, comparison: .workingTreeToHead, direction: .next)?.id
            == ChangeItem.ID(group: .unstaged, path: RepoPath("a.txt")))
        // 端の先はない
        #expect(list.item(adjacentTo: a, comparison: .indexToHead, direction: .previous) == nil)
        let c = DiffTabLocation.workspace(try #require(WorkspacePath("c.txt")))
        #expect(list.item(adjacentTo: c, comparison: .workingTreeToIndex, direction: .next) == nil)
    }

    /// 一覧にないファイル（変更がなくなった）からは、次は先頭、前は末尾。ワークスペースの外の項目も並びに入る（T55）
    @Test func adjacentItemsFromUnlistedFileAndOutsideItems() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/app", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        let list = Self.list([
            Self.tracked("README.md", staged: nil, unstaged: .modified),
            Self.tracked("app/a.swift", staged: nil, unstaged: .modified),
            Self.tracked("app/b.swift", staged: nil, unstaged: .modified),
        ], mapping: mapping)
        #expect(list.navigableItems.map(\.path) == [RepoPath("README.md"), RepoPath("app/a.swift"), RepoPath("app/b.swift")])
        #expect(list.navigableItems.map(\.diffLocation) == [
            .outsideWorkspace(RepoPath("README.md")),
            .workspace(try #require(WorkspacePath("a.swift"))),
            .workspace(try #require(WorkspacePath("b.swift"))),
        ])
        let gone = DiffTabLocation.workspace(try #require(WorkspacePath("gone.swift")))
        #expect(list.item(adjacentTo: gone, comparison: .workingTreeToIndex, direction: .next)?.path == RepoPath("README.md"))
        #expect(list.item(adjacentTo: gone, comparison: .workingTreeToIndex, direction: .previous)?.path == RepoPath("app/b.swift"))
        #expect(list.item(adjacentTo: nil, comparison: nil, direction: .next)?.path == RepoPath("README.md"))
        // a の前はワークスペースの外の README.md、README.md の次は a
        let a = DiffTabLocation.workspace(try #require(WorkspacePath("a.swift")))
        #expect(list.item(adjacentTo: a, comparison: .workingTreeToIndex, direction: .previous)?.path == RepoPath("README.md"))
        let readme = DiffTabLocation.outsideWorkspace(RepoPath("README.md"))
        #expect(list.item(adjacentTo: readme, comparison: .workingTreeToIndex, direction: .next)?.path == RepoPath("app/a.swift"))
        #expect(list.item(adjacentTo: readme, comparison: .workingTreeToIndex, direction: .previous) == nil)
    }

    /// 差分を開く先（T55）。中はワークスペースのパス、外はリポジトリのパス、UTF-8 でないパスは開けない
    @Test func diffLocationOfItems() throws {
        let mapping = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/app", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        let invalid = RepoPath(bytes: [0x61, 0xFF, 0x2E, 0x74, 0x78, 0x74])
        let list = Self.list([
            Self.tracked("docs/x.md", staged: nil, unstaged: .modified),
            Self.tracked("app/a.swift", staged: nil, unstaged: .modified),
            .untracked(invalid),
        ], mapping: mapping)
        let items = list.groups.flatMap(\.items)
        #expect(items.first { $0.path == RepoPath("docs/x.md") }?.diffLocation == .outsideWorkspace(RepoPath("docs/x.md")))
        #expect(items.first { $0.path == RepoPath("app/a.swift") }?.diffLocation == .workspace(try #require(WorkspacePath("a.swift"))))
        let invalidItem = try #require(items.first { $0.path == invalid })
        #expect(invalidItem.diffLocation == nil)
        #expect(!list.navigableItems.contains { $0.path == invalid })
    }
}
