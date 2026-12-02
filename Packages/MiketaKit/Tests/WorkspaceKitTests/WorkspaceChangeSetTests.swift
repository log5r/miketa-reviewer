import Testing
import WorkspaceKit

struct WorkspaceChangeSetTests {
    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
    private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }
    private func subtree(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .subtree) }

    @Test func removesDuplicateItems() {
        let set = WorkspaceChangeSet([item("a.txt"), item("a.txt"), item("b.txt")])
        #expect(set.items == [path("a.txt"), path("b.txt")])
        #expect(set.subtrees.isEmpty)
    }

    @Test func subtreeAbsorbsItemsAndSubtreesBelowIt() {
        let set = WorkspaceChangeSet([
            item("dir/a.txt"), item("dir"), subtree("dir/sub"), item("other.txt"),
            subtree("dir"),
            item("dir/later.txt"), subtree("dir/sub2"),
        ])
        #expect(set.subtrees == [path("dir")])
        #expect(set.items == [path("other.txt")])
    }

    @Test func rootSubtreeAbsorbsEverything() {
        let set = WorkspaceChangeSet([item("a"), subtree("b"), subtree(""), item("c")])
        #expect(set.subtrees == [.root])
        #expect(set.items.isEmpty)
    }

    @Test func reportsScopeAffectingPath() {
        let set = WorkspaceChangeSet([item("a.txt"), subtree("dir")])
        #expect(set.scope(affecting: path("a.txt")) == .item)
        #expect(set.scope(affecting: path("dir")) == .subtree)
        #expect(set.scope(affecting: path("dir/x/y.txt")) == .subtree)
        #expect(set.scope(affecting: path("b.txt")) == nil)
        #expect(set.scope(affecting: path("dirx")) == nil)
    }

    @Test func mergesSets() {
        var first = WorkspaceChangeSet([item("a"), item("dir/x")])
        first.formUnion(WorkspaceChangeSet([subtree("dir"), item("b")]))
        #expect(first == WorkspaceChangeSet([item("a"), item("b"), subtree("dir")]))
        #expect(!first.isEmpty)
        #expect(WorkspaceChangeSet().isEmpty)
    }
}
