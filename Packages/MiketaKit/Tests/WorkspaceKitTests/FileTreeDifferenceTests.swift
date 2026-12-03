import Foundation
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }
private func subtree(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .subtree) }
private func changes(_ events: FileSystemEvent...) -> WorkspaceChangeSet { WorkspaceChangeSet(events) }

/// `NSOutlineView` の行の扱いをまねたもの。差を行の操作として順に適用し、データソースには新しい写しから答える。
/// 不正な操作（ない親への挿入、範囲外の添字）は記録して失敗にする
@MainActor
private struct OutlineSimulator {
    /// 展開している項目 → 表示している子
    private(set) var expanded: [ObjectIdentifier: [FileTreeNode]] = [:]
    let root: FileTreeNode
    private(set) var problems: [String] = []

    init(root: FileTreeNode, snapshot: FileTreeSnapshot) {
        self.root = root
        expanded[ObjectIdentifier(root)] = snapshot.children(of: root)
        reloadExpanded(below: root, from: snapshot)
    }

    /// `reloadData()` の後に、写しで展開している項目を開いたのと同じ状態
    private mutating func reloadExpanded(below node: FileTreeNode, from snapshot: FileTreeSnapshot) {
        for child in expanded[ObjectIdentifier(node)] ?? [] where snapshot.isExpanded(child) {
            expanded[ObjectIdentifier(child)] = snapshot.children(of: child)
            reloadExpanded(below: child, from: snapshot)
        }
    }

    mutating func apply(_ difference: FileTreeDifference, dataSource snapshot: FileTreeSnapshot) {
        for node in difference.collapsed {
            if !isVisible(node) { problems.append("見えない項目を折りたたんだ: \(node.path)") }
            expanded[ObjectIdentifier(node)] = nil
        }
        for change in difference.childChanges {
            let id = ObjectIdentifier(change.parent)
            guard var children = expanded[id] else {
                problems.append("展開していない親への操作: \(change.parent.path)")
                continue
            }
            for index in change.removed.reversed() {
                guard index < children.count else {
                    problems.append("範囲外の削除: \(change.parent.path) \(index)")
                    continue
                }
                let removed = children.remove(at: index)
                forget(removed)
            }
            let source = snapshot.children(of: change.parent)
            for index in change.inserted {
                guard index <= children.count, index < source.count else {
                    problems.append("範囲外の挿入: \(change.parent.path) \(index)")
                    continue
                }
                children.insert(source[index], at: index)
            }
            for index in change.updated where index >= children.count || children[index] !== source[index] {
                problems.append("更新の添字が合わない: \(change.parent.path) \(index)")
            }
            expanded[id] = children
        }
        for node in difference.expanded {
            if !isVisible(node) { problems.append("見えない項目を展開した: \(node.path)") }
            expanded[ObjectIdentifier(node)] = snapshot.children(of: node)
        }
    }

    /// 削除した項目と、その配下の展開状態を忘れる
    private mutating func forget(_ node: FileTreeNode) {
        guard let children = expanded.removeValue(forKey: ObjectIdentifier(node)) else { return }
        children.forEach { forget($0) }
    }

    private func isVisible(_ node: FileTreeNode) -> Bool {
        rows().contains { $0 === node }
    }

    /// 表示している行（深さ優先）
    func rows() -> [FileTreeNode] {
        var result: [FileTreeNode] = []
        func visit(_ node: FileTreeNode) {
            for child in expanded[ObjectIdentifier(node)] ?? [] {
                result.append(child)
                visit(child)
            }
        }
        visit(root)
        return result
    }
}

/// 写しで見える行（深さ優先）
@MainActor
private func rows(of snapshot: FileTreeSnapshot, root: FileTreeNode) -> [FileTreeNode] {
    var result: [FileTreeNode] = []
    func visit(_ node: FileTreeNode) {
        guard snapshot.isExpanded(node) else { return }
        for child in snapshot.children(of: node) {
            result.append(child)
            visit(child)
        }
    }
    visit(root)
    return result
}

@MainActor
private func makeLoadedTree(_ host: FakeWorkspaceHost) async -> FileTree {
    let tree = FileTree(listing: host)
    tree.loadRoot()
    await tree.waitForPendingLoads()
    return tree
}

@MainActor
struct FileTreeDifferenceTests {
    @Test func firstLoadInsertsAllChildrenOfRoot() async {
        let host = FakeWorkspaceHost()
        host.addFile("b.txt")
        host.addFile("a.txt")
        let tree = FileTree(listing: host)
        let before = tree.snapshot()
        #expect(before.children(of: tree.root).isEmpty)
        #expect(before.isExpanded(tree.root))

        tree.loadRoot()
        await tree.waitForPendingLoads()
        let difference = tree.snapshot().difference(from: before)

        #expect(difference.collapsed.isEmpty)
        #expect(difference.expanded.isEmpty)
        #expect(difference.childChanges.count == 1)
        let change = difference.childChanges[0]
        #expect(change.parent === tree.root)
        #expect(change.removed.isEmpty)
        #expect(change.inserted == IndexSet(0..<2))
        #expect(change.updated.isEmpty)
    }

    @Test func reportsPositionsOfInsertionRemovalAndUpdate() async throws {
        let host = FakeWorkspaceHost()
        for name in ["a", "c", "e", "g"] { host.addFile(name, size: 1) }
        let tree = await makeLoadedTree(host)
        let before = tree.snapshot()

        host.addFile("b")            // 新しい並びの 1
        host.remove("e")             // 前の並びの 2
        host.addFile("g", size: 9)   // 更新。新しい並びの 3
        tree.apply(changes(item("b"), item("e"), item("g")))
        await tree.waitForPendingLoads()
        let after = tree.snapshot()
        let difference = after.difference(from: before)

        #expect(after.children(of: tree.root).map(\.name) == ["a", "b", "c", "g"])
        let change = try #require(difference.childChanges.first)
        #expect(difference.childChanges.count == 1)
        #expect(change.removed == [2])
        #expect(change.inserted == [1])
        #expect(change.updated == [3])
    }

    @Test func noChangeGivesEmptyDifference() async {
        let host = FakeWorkspaceHost()
        host.addFile("a")
        let tree = await makeLoadedTree(host)
        let before = tree.snapshot()
        tree.apply(changes(item("a")))
        await tree.waitForPendingLoads()
        #expect(tree.snapshot().difference(from: before).isEmpty)
    }

    @Test func multipleDirectoriesInOneUpdate() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("x")
        host.addDirectory("y")
        host.addFile("x/1")
        host.addFile("y/1")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("x"))))
        tree.expand(try #require(tree.node(at: path("y"))))
        await tree.waitForPendingLoads()
        let before = tree.snapshot()
        var outline = OutlineSimulator(root: tree.root, snapshot: before)

        host.addFile("x/0")
        host.remove("y/1")
        host.addFile("top")
        tree.apply(changes(item("x/0"), item("y/1"), item("top")))
        await tree.waitForPendingLoads()
        let after = tree.snapshot()
        let difference = after.difference(from: before)

        #expect(difference.childChanges.map(\.parent.path) == [.root, path("x"), path("y")])
        outline.apply(difference, dataSource: after)
        #expect(outline.problems.isEmpty)
        #expect(outline.rows().map(\.path) == rows(of: after, root: tree.root).map(\.path))
    }

    @Test func removedParentHidesExpandedDescendants() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("p")
        host.addDirectory("p/c")
        host.addFile("p/c/f")
        host.addFile("keep")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("p"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("p/c"))))
        await tree.waitForPendingLoads()
        let before = tree.snapshot()
        var outline = OutlineSimulator(root: tree.root, snapshot: before)

        host.remove("p")
        tree.apply(changes(subtree("p")))
        await tree.waitForPendingLoads()
        let after = tree.snapshot()
        let difference = after.difference(from: before)

        // 親の削除だけが出て、配下の折りたたみや削除は出ない
        #expect(difference.collapsed.isEmpty)
        #expect(difference.childChanges.count == 1)
        #expect(difference.childChanges.first?.parent === tree.root)
        #expect(difference.childChanges.first?.removed == [1])
        outline.apply(difference, dataSource: after)
        #expect(outline.problems.isEmpty)
        #expect(outline.rows().map(\.path) == [path("keep")])
    }

    @Test func collapseAndRestoredExpansionAppearAsSteps() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addDirectory("a/b")
        host.addFile("a/b/f")
        host.addDirectory("z")
        let tree = await makeLoadedTree(host)
        let before = tree.snapshot()
        var outline = OutlineSimulator(root: tree.root, snapshot: before)

        tree.restoreExpandedPaths([path("a"), path("a/b"), path("z")])
        await tree.waitForPendingLoads()
        let expandedSnapshot = tree.snapshot()
        let expanding = expandedSnapshot.difference(from: before)
        #expect(expanding.expanded.map(\.path) == [path("a"), path("z"), path("a/b")])
        outline.apply(expanding, dataSource: expandedSnapshot)
        #expect(outline.problems.isEmpty)
        #expect(outline.rows().map(\.path) == rows(of: expandedSnapshot, root: tree.root).map(\.path))

        tree.collapse(try #require(tree.node(at: path("a"))))
        let collapsedSnapshot = tree.snapshot()
        let collapsing = collapsedSnapshot.difference(from: expandedSnapshot)
        #expect(collapsing.collapsed.map(\.path) == [path("a")])   // 配下の a/b は出ない
        #expect(collapsing.childChanges.isEmpty)
        outline.apply(collapsing, dataSource: collapsedSnapshot)
        #expect(outline.problems.isEmpty)
        #expect(outline.rows().map(\.path) == [path("a"), path("z")])
    }

    @Test func expansionBeforeLoadThenInsertion() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("d")
        host.addFile("d/f")
        let tree = await makeLoadedTree(host)
        let initial = tree.snapshot()
        host.hold("d")
        tree.expand(try #require(tree.node(at: path("d"))))

        // 読み込み中は子が空のまま展開として出る
        let loading = tree.snapshot()
        let first = loading.difference(from: initial)
        #expect(first.expanded.map(\.path) == [path("d")])
        #expect(first.childChanges.isEmpty)

        host.release("d")
        await tree.waitForPendingLoads()
        let loaded = tree.snapshot()
        let second = loaded.difference(from: loading)
        #expect(second.expanded.isEmpty)
        #expect(second.childChanges.map(\.parent.path) == [path("d")])
        #expect(second.childChanges.first?.inserted == [0])
    }

    /// 偽のホストを乱数で変え、差を適用した表示が毎回写しと一致することを確かめる
    @Test(arguments: [1, 2, 3, 4] as [UInt64])
    func randomUpdatesKeepOutlineInSync(seed: UInt64) async throws {
        var random = SeededRandomNumberGenerator(seed: seed)
        let host = FakeWorkspaceHost()
        let tree = await makeLoadedTree(host)
        var directories: [String] = [""]
        var files: [String] = []
        var counter = 0
        var snapshot = tree.snapshot()
        var outline = OutlineSimulator(root: tree.root, snapshot: snapshot)

        func child(of parent: String, _ name: String) -> String { parent.isEmpty ? name : parent + "/" + name }

        for _ in 0..<60 {
            var events: [FileSystemEvent] = []
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                counter += 1
                switch Int.random(in: 0..<6, using: &random) {
                case 0, 1:
                    let parent = directories.randomElement(using: &random)!
                    let name = child(of: parent, "f\(counter)")
                    host.addFile(name)
                    files.append(name)
                    events.append(item(name))
                case 2:
                    let parent = directories.randomElement(using: &random)!
                    let name = child(of: parent, "d\(counter)")
                    host.addDirectory(name)
                    directories.append(name)
                    events.append(subtree(name))
                case 3 where !files.isEmpty:
                    let name = files.remove(at: Int.random(in: 0..<files.count, using: &random))
                    host.remove(name)
                    events.append(item(name))
                case 4 where directories.count > 1:
                    let name = directories[Int.random(in: 1..<directories.count, using: &random)]
                    host.remove(name)
                    directories.removeAll { $0 == name || $0.hasPrefix(name + "/") }
                    files.removeAll { $0.hasPrefix(name + "/") }
                    events.append(subtree(name))
                default:
                    let name = files.randomElement(using: &random) ?? "none"
                    if name != "none" {
                        host.addFile(name, size: Int64(counter))
                        events.append(item(name))
                    }
                }
            }
            tree.apply(WorkspaceChangeSet(events))
            // 見えているディレクトリをいくつか展開・折りたたむ
            for node in rows(of: tree.snapshot(), root: tree.root) where node.isExpandable && Int.random(in: 0..<4, using: &random) == 0 {
                if node.isExpanded { tree.collapse(node) } else { tree.expand(node) }
            }
            await tree.waitForPendingLoads()

            // UI が毎回ではなく、ときどき購読の値を受け取る場合も含める
            guard Bool.random(using: &random) else { continue }
            let next = tree.snapshot()
            outline.apply(next.difference(from: snapshot), dataSource: next)
            snapshot = next
            #expect(outline.problems.isEmpty)
            #expect(outline.rows().map(ObjectIdentifier.init) == rows(of: next, root: tree.root).map(ObjectIdentifier.init))
        }
    }
}
