import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// モデルの差から行の操作を作る部分（設計書 2.5）。`NSOutlineView` は使わない。
@MainActor
struct FileTreeRowUpdateTests {
    private let listing = InMemoryFileListing()
    private let tree: FileTree

    init() {
        tree = FileTree(listing: listing)
    }

    private func node(_ path: String) throws -> FileTreeNode {
        try #require(tree.node(at: WorkspacePath(path)!))
    }

    /// `body` でモデルを変え、読み込みが落ち着いた後の差を行の操作にする
    private func operations(after body: () throws -> Void) async rethrows -> [FileTreeRowOperation] {
        let before = tree.snapshot()
        try body()
        await tree.waitForPendingLoads()
        let after = tree.snapshot()
        return FileTreeRowUpdate.operations(for: after.difference(from: before), in: after, root: tree.root)
    }

    private func loadRoot(_ names: [String]) async {
        for name in names {
            if name.hasSuffix("/") {
                listing.addDirectory(String(name.dropLast()))
            } else {
                listing.addFile(name)
            }
        }
        tree.loadRoot()
        await tree.waitForPendingLoads()
    }

    @Test func firstListingInsertsTopLevelRowsWithoutParent() async {
        listing.addFile("b.txt")
        listing.addDirectory("a")

        let operations = await operations { tree.loadRoot() }

        // ルートは行にしないので、親は nil
        #expect(operations == [.insert(IndexSet(0..<2), parent: nil)])
    }

    @Test func expandingFolderExpandsRowThenInsertsLoadedChildren() async throws {
        await loadRoot(["Sources/", "README.md"])
        listing.addFile("Sources/main.swift")
        listing.addFile("Sources/util.swift")
        let sources = try node("Sources")

        // 展開した直後（子を読む前）は展開だけ
        let before = tree.snapshot()
        tree.expand(sources)
        let expanding = tree.snapshot()
        #expect(FileTreeRowUpdate.operations(for: expanding.difference(from: before), in: expanding, root: tree.root)
            == [.expand(sources)])

        // 読み終えると、子の挿入になる
        await tree.waitForPendingLoads()
        let loaded = tree.snapshot()
        #expect(FileTreeRowUpdate.operations(for: loaded.difference(from: expanding), in: loaded, root: tree.root)
            == [.insert(IndexSet(0..<2), parent: sources)])
    }

    @Test func expandingAndLoadingAtOnceExpandsAfterTheParentRowExists() async throws {
        await loadRoot(["Sources/"])
        listing.addFile("Sources/main.swift")
        let sources = try node("Sources")

        // 購読が 1 回にまとめて受け取った場合: 展開してから行を作る（展開でデータソースから子を読む）
        let operations = await operations { tree.expand(sources) }

        #expect(operations == [.expand(sources)])
    }

    @Test func externalCreationAndDeletionBecomeRemoveThenInsertInTheSameParent() async {
        await loadRoot(["a.txt", "c.txt"])
        listing.remove("a.txt")
        listing.addFile("b.txt")
        listing.addFile("d.txt")

        let operations = await operations {
            tree.apply(WorkspaceChangeSet([
                FileSystemEvent(path: WorkspacePath("a.txt")!, scope: .item),
                FileSystemEvent(path: WorkspacePath("b.txt")!, scope: .item),
            ]))
        }

        // 削除は前の写しの添字、挿入は後の写しの添字（b.txt, c.txt, d.txt）
        #expect(operations == [.remove(IndexSet(integer: 0), parent: nil), .insert(IndexSet([0, 2]), parent: nil)])
    }

    @Test func changedStampReloadsTheSameRow() async throws {
        await loadRoot(["a.txt", "b.txt"])
        listing.addFile("b.txt", size: 10)

        let operations = await operations {
            tree.apply(WorkspaceChangeSet([FileSystemEvent(path: WorkspacePath("b.txt")!, scope: .item)]))
        }

        #expect(operations == [.reload(try node("b.txt"))])
    }

    @Test func collapsingFolderCollapsesRowOnly() async throws {
        await loadRoot(["Sources/"])
        listing.addFile("Sources/main.swift")
        let sources = try node("Sources")
        tree.expand(sources)
        await tree.waitForPendingLoads()

        let operations = await operations { tree.collapse(sources) }

        // 配下の行は折りたたみで消えるので、子の削除は出さない
        #expect(operations == [.collapse(sources)])
    }

    @Test func changesInNestedFoldersComeShallowerParentFirst() async throws {
        await loadRoot(["Sources/", "z.txt"])
        listing.addDirectory("Sources/Core")
        let sources = try node("Sources")
        tree.expand(sources)
        await tree.waitForPendingLoads()
        let core = try node("Sources/Core")
        tree.expand(core)
        await tree.waitForPendingLoads()
        listing.addFile("Sources/Core/new.swift")
        listing.addFile("a.txt")

        let operations = await operations {
            tree.apply(WorkspaceChangeSet([
                FileSystemEvent(path: WorkspacePath("Sources/Core/new.swift")!, scope: .item),
                FileSystemEvent(path: WorkspacePath("a.txt")!, scope: .item),
            ]))
        }

        #expect(operations == [.insert(IndexSet(integer: 0), parent: nil), .insert(IndexSet(integer: 0), parent: core)])
    }

    @Test func removedFolderWithExpandedChildrenIsASingleRemoval() async throws {
        await loadRoot(["Sources/", "z.txt"])
        listing.addDirectory("Sources/Core")
        let sources = try node("Sources")
        tree.expand(sources)
        await tree.waitForPendingLoads()
        tree.expand(try node("Sources/Core"))
        await tree.waitForPendingLoads()
        listing.remove("Sources")

        let operations = await operations {
            tree.apply(WorkspaceChangeSet([FileSystemEvent(path: WorkspacePath("Sources")!, scope: .subtree)]))
        }

        // 消えた階層の配下は、親の削除に含まれる
        #expect(operations == [.remove(IndexSet(integer: 0), parent: nil)])
    }
}
