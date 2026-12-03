import Foundation
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }
private func subtree(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .subtree) }
private func changes(_ events: FileSystemEvent...) -> WorkspaceChangeSet { WorkspaceChangeSet(events) }

@MainActor
private func names(_ node: FileTreeNode?) -> [String]? {
    node?.children?.map(\.name)
}

/// 偽のホストで、ルートを読み終えた木を作る
@MainActor
private func makeLoadedTree(_ host: FakeWorkspaceHost) async -> FileTree {
    let tree = FileTree(listing: host)
    tree.loadRoot()
    await tree.waitForPendingLoads()
    return tree
}

@MainActor
struct FileTreeLoadingTests {
    @Test func readsOnlyRootAtFirst() async {
        let host = FakeWorkspaceHost()
        host.addDirectory("src")
        host.addDirectory("src/lib")
        host.addFile("src/lib/a.swift")
        host.addFile("README.md")

        let tree = await makeLoadedTree(host)

        #expect(host.listedPaths == [.root])
        #expect(names(tree.root) == ["README.md", "src"])
        let source = try! #require(tree.node(at: path("src")))
        #expect(source.isExpandable)
        #expect(!source.isExpanded)
        #expect(source.children == nil)
    }

    /// 一覧の名前（ホストが作る NFD）と形の違うパス（NFC）でも項目を引ける（T14 の作成・複製の結果の行を選ぶ）
    @Test func nodeLookupIgnoresTheNormalizationForm() async throws {
        let host = FakeWorkspaceHost()
        let decomposed = "a \u{30D2}\u{309A}.txt"   // ヒ + 半濁点（NFD）
        let composed = "a \u{30D4}.txt"              // ピ（NFC）
        for name in ["a.txt", decomposed, "a z.txt", "A \u{30D4}.txt", "b"] {
            host.addFile(name)
        }
        host.addDirectory("\u{30D5}\u{3099}")       // ブ（NFD）
        let tree = await makeLoadedTree(host)

        let node = try #require(tree.node(at: path(composed)))
        #expect(node.name.unicodeScalars.elementsEqual(decomposed.unicodeScalars))
        #expect(tree.node(at: path(decomposed)) === node)
        #expect(tree.node(at: path("\u{30D6}")) != nil)
        #expect(tree.node(at: path("a \u{30D4}\u{30D4}.txt")) == nil)
        for name in ["a.txt", "a z.txt", "A \u{30D4}.txt", "b"] {
            #expect(tree.node(at: path(name))?.name == name)
        }
    }

    @Test func expandingReadsOnlyThatDirectory() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("src")
        host.addDirectory("src/lib")
        host.addFile("src/lib/a.swift")
        host.addFile("src/main.swift")
        host.addDirectory("docs")
        let tree = await makeLoadedTree(host)

        let source = try #require(tree.node(at: path("src")))
        tree.expand(source)
        #expect(source.isExpanded)
        #expect(source.isLoading)
        await tree.waitForPendingLoads()

        #expect(host.listedPaths == [.root, path("src")])
        #expect(names(source) == ["lib", "main.swift"])
        #expect(tree.node(at: path("src/lib"))?.children == nil)
        #expect(tree.expandedPaths == [path("src")])
    }

    @Test func eventsInUnloadedDirectoriesDoNotRead() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("src")
        host.addDirectory("src/lib")
        let tree = await makeLoadedTree(host)
        host.clearCalls()

        host.addFile("src/lib/new.swift")
        tree.apply(changes(item("src/lib/new.swift"), subtree("src/lib"), item("src/other.swift")))
        await tree.waitForPendingLoads()
        #expect(host.listedPaths.isEmpty)

        // 展開した階層の配下でも、未展開の階層のイベントでは読まない
        tree.expand(try #require(tree.node(at: path("src"))))
        await tree.waitForPendingLoads()
        host.clearCalls()
        tree.apply(changes(item("src/lib/new.swift"), subtree("src/lib/deeper")))
        await tree.waitForPendingLoads()
        #expect(host.listedPaths.isEmpty)
    }

    @Test func appliesCreationDeletionAndRename() async throws {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        host.addDirectory("dir")
        host.addFile("dir/inner.txt")
        let tree = await makeLoadedTree(host)
        let directory = try #require(tree.node(at: path("dir")))
        tree.expand(directory)
        await tree.waitForPendingLoads()
        let original = try #require(tree.node(at: path("a.txt")))

        host.addFile("b.txt")
        tree.apply(changes(item("b.txt")))
        await tree.waitForPendingLoads()
        #expect(names(tree.root) == ["a.txt", "b.txt", "dir"])
        #expect(tree.node(at: path("a.txt")) === original)   // 残った項目は同じオブジェクト

        host.remove("b.txt")
        tree.apply(changes(item("b.txt")))
        await tree.waitForPendingLoads()
        #expect(names(tree.root) == ["a.txt", "dir"])

        // 名前変更は元と先の両方に届く
        host.move("a.txt", to: "c.txt")
        tree.apply(changes(item("a.txt"), item("c.txt")))
        await tree.waitForPendingLoads()
        #expect(names(tree.root) == ["c.txt", "dir"])
        #expect(original.detachedRevision != nil)

        // ディレクトリの名前変更は .subtree で届き、配下の項目のイベントは来ない
        host.move("dir", to: "renamed")
        tree.apply(changes(subtree("dir"), subtree("renamed")))
        await tree.waitForPendingLoads()
        #expect(names(tree.root) == ["c.txt", "renamed"])
        #expect(directory.detachedRevision != nil)
        #expect(tree.node(at: path("renamed"))?.isExpanded == false)
        #expect(tree.expandedPaths.isEmpty)   // 消えた階層の展開状態は除く
    }

    @Test func mustScanSubDirsRereadsLoadedDescendants() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("src")
        host.addDirectory("src/lib")
        host.addDirectory("src/closed")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("src"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("src/lib"))))
        await tree.waitForPendingLoads()
        host.clearCalls()

        host.addFile("src/lib/added.swift")
        host.addFile("src/added.swift")
        host.addFile("src/closed/hidden.swift")
        tree.apply(changes(subtree("src")))
        await tree.waitForPendingLoads()

        #expect(Set(host.listedPaths) == [.root, path("src"), path("src/lib")])
        #expect(names(tree.node(at: path("src"))) == ["added.swift", "closed", "lib"])
        #expect(names(tree.node(at: path("src/lib"))) == ["added.swift"])
    }

    @Test func rootSubtreeRereadsEverythingLoaded() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addDirectory("b")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("a"))))
        await tree.waitForPendingLoads()
        host.clearCalls()

        tree.apply(changes(subtree("")))
        await tree.waitForPendingLoads()

        #expect(Set(host.listedPaths) == [.root, path("a")])
    }

    @Test func updatesStampInPlaceAndReplacesOnKindChange() async throws {
        let host = FakeWorkspaceHost()
        host.addFile("file.txt", size: 1)
        host.addFile("becomes-dir", size: 1)
        let tree = await makeLoadedTree(host)
        let file = try #require(tree.node(at: path("file.txt")))
        let changing = try #require(tree.node(at: path("becomes-dir")))

        host.addFile("file.txt", size: 2)
        host.remove("becomes-dir")
        host.addDirectory("becomes-dir")
        tree.apply(changes(item("file.txt"), subtree("becomes-dir")))
        await tree.waitForPendingLoads()

        #expect(tree.node(at: path("file.txt")) === file)
        #expect(file.entry.stamp?.size == 2)
        let replaced = try #require(tree.node(at: path("becomes-dir")))
        #expect(replaced !== changing)
        #expect(replaced.isExpandable)
    }

    @Test func rereadsAfterInFlightLoadWhenChangesArrive() async throws {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        let tree = FileTree(listing: host)
        host.hold("")
        tree.loadRoot()
        await host.waitUntilHeld("")

        // 読み込み中の変化は、終わった後にもう一度読んで反映する
        host.addFile("b.txt")
        tree.apply(changes(item("b.txt")))
        tree.apply(changes(item("c.txt")))
        host.release("")
        await tree.waitForPendingLoads()

        #expect(host.listedPaths == [.root, .root])
        #expect(names(tree.root) == ["a.txt", "b.txt"])
    }

    @Test func failureKeepsReasonAndEmptiesChildren() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("locked")
        host.addFile("locked/secret.txt")
        host.setFailure(.permissionDenied(path("locked")), for: "locked")
        let tree = await makeLoadedTree(host)
        let locked = try #require(tree.node(at: path("locked")))

        tree.expand(locked)
        await tree.waitForPendingLoads()
        #expect(locked.loadError == .permissionDenied(path("locked")))
        #expect(names(locked) == [])

        host.setFailure(nil, for: "locked")
        tree.apply(changes(item("locked/secret.txt")))
        await tree.waitForPendingLoads()
        #expect(locked.loadError == nil)
        #expect(names(locked) == ["secret.txt"])
    }

    @Test func nodeLookupCoversOnlyLoadedRange() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addFile("a/x.txt")
        let tree = await makeLoadedTree(host)
        #expect(tree.node(at: .root) === tree.root)
        #expect(tree.node(at: path("a"))?.name == "a")
        #expect(tree.node(at: path("a/x.txt")) == nil)
        #expect(tree.node(at: path("missing")) == nil)
    }
}

@MainActor
struct FileTreeCancellationTests {
    @Test func collapsingDuringLoadDiscardsResult() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("big")
        host.addFile("big/a.txt")
        let tree = await makeLoadedTree(host)
        let big = try #require(tree.node(at: path("big")))
        host.hold("big")
        tree.expand(big)
        await host.waitUntilHeld("big")

        tree.collapse(big)
        let revision = tree.revision
        host.release("big")
        try await Task.sleep(for: .milliseconds(100))
        await tree.waitForPendingLoads()

        #expect(big.children == nil)
        #expect(!big.isLoading)
        #expect(tree.revision == revision)
    }

    @Test func staleResultFromEarlierExpansionIsNotApplied() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("dir")
        host.addFile("dir/old.txt")
        let tree = await makeLoadedTree(host)
        let directory = try #require(tree.node(at: path("dir")))

        host.hold("dir")
        tree.expand(directory)            // 1 回目は古い中身を読んで止まる
        await host.waitUntilHeld("dir")
        host.remove("dir/old.txt")
        host.addFile("dir/new.txt")
        tree.collapse(directory)
        tree.expand(directory)            // 2 回目は新しい中身を読んで止まる
        await host.waitUntilHeld("dir", count: 2)

        // 新しいほうを先に終え、古いほうを後から返しても反映しない
        host.releaseLatest("dir")
        await tree.waitForPendingLoads()
        #expect(names(directory) == ["new.txt"])
        let revision = tree.revision
        host.release("dir")
        try await Task.sleep(for: .milliseconds(100))

        #expect(names(directory) == ["new.txt"])
        #expect(!directory.isLoading)
        #expect(tree.revision == revision)
    }

    @Test func resultWaitingForMainActorIsDiscardedAfterCollapse() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("dir")
        host.addFile("dir/old.txt")
        let tree = await makeLoadedTree(host)
        let directory = try #require(tree.node(at: path("dir")))

        host.hold("dir")
        tree.expand(directory)
        await host.waitUntilHeld("dir")
        // 1 回目の一覧をメインアクターの外で終わらせる。結果はメインアクターが空くのを待つ（キャンセルの確認を過ぎている）
        host.release("dir")
        usleep(100_000)
        host.remove("dir/old.txt")
        host.addFile("dir/new.txt")
        host.hold("dir")
        tree.collapse(directory)
        tree.expand(directory)
        await host.waitUntilHeld("dir", count: 2)   // ここで 1 回目の結果がメインアクターに届く
        try await Task.sleep(for: .milliseconds(50))

        #expect(directory.children == nil)
        #expect(directory.isLoading)
        host.release("dir")
        await tree.waitForPendingLoads()
        #expect(names(directory) == ["new.txt"])
    }

    @Test func cancelLoadingStopsAllLoadsAndFurtherReads() async throws {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        let tree = FileTree(listing: host)
        host.hold("")
        tree.loadRoot()
        await host.waitUntilHeld("")

        tree.cancelLoading()
        host.release("")
        await tree.waitForPendingLoads()
        #expect(tree.root.children == nil)

        tree.apply(changes(subtree("")))
        await tree.waitForPendingLoads()
        #expect(host.listedPaths == [.root])
    }
}

@MainActor
struct FileTreeRulesTests {
    @Test func showsDotFilesButHidesGitDirectoryAndDSStoreAtEveryLevel() async throws {
        let host = FakeWorkspaceHost()
        for parent in ["", "nested/"] {
            if !parent.isEmpty { host.addDirectory(String(parent.dropLast())) }
            host.addFile(parent + ".gitignore")
            host.addDirectory(parent + ".github")
            host.addDirectory(parent + ".git")
            host.addFile(parent + ".DS_Store")
            host.addFile(parent + "main.swift")
        }
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("nested"))))
        await tree.waitForPendingLoads()

        for directory in [tree.root, try #require(tree.node(at: path("nested")))] {
            let shown = Set(names(directory) ?? [])
            #expect(shown.isSuperset(of: [".gitignore", ".github", "main.swift"]))
            #expect(!shown.contains(".git"))
            #expect(!shown.contains(".DS_Store"))
        }
    }

    @Test func filterHidesGitOnlyWhenDirectory() {
        let filter = FileTreeFilter.default
        // 仕様 FT-01 は「.git ディレクトリ」。ワークツリーの .git ファイルは表示対象のまま
        #expect(!filter.includes(FileEntry(path: path(".git"), kind: .directory)))
        #expect(filter.includes(FileEntry(path: path(".git"), kind: .file)))
        #expect(!filter.includes(FileEntry(path: path("a/.DS_Store"), kind: .file)))
        #expect(filter.includes(FileEntry(path: path(".gitattributes"), kind: .file)))
    }

    @Test func ordersLikeFinderWithoutSeparatingFolders() async {
        let host = FakeWorkspaceHost()
        host.addFile("file10.txt")
        host.addFile("file2.txt")
        host.addFile("Banana")
        host.addDirectory("apple")
        host.addDirectory("cherry")
        host.addFile("B2")
        let tree = await makeLoadedTree(host)
        // 大文字小文字を区別せず、数字は数として比べ、フォルダとファイルを分けない
        #expect(names(tree.root) == ["apple", "B2", "Banana", "cherry", "file2.txt", "file10.txt"])
    }

    @Test func orderingIsTotal() {
        #expect(FileTreeOrdering.areInIncreasingOrder("a", "b"))
        #expect(!FileTreeOrdering.areInIncreasingOrder("b", "a"))
        #expect(FileTreeOrdering.areInIncreasingOrder("file2", "file10"))
        // 比較で等しいものも順序が決まる（どちらか一方だけが真）
        let pairs = [("a.txt", "A.txt"), ("x", "x")]
        for (lhs, rhs) in pairs {
            let forward = FileTreeOrdering.areInIncreasingOrder(lhs, rhs)
            let backward = FileTreeOrdering.areInIncreasingOrder(rhs, lhs)
            #expect(!(forward && backward))
            #expect((forward || backward) == (lhs != rhs))
        }
    }

    @Test func arrangingWithPreviousOrderMatchesFullSort() throws {
        var random = SeededRandomNumberGenerator(seed: 7)
        let alphabet = Array("aAbB0123._-日本")
        func randomName() -> String {
            while true {
                let name = String((0..<Int.random(in: 1...6, using: &random)).map { _ in alphabet.randomElement(using: &random)! })
                if WorkspacePath.isValidComponent(name) { return name }
            }
        }
        for _ in 0..<200 {
            let before = Set((0..<Int.random(in: 0...30, using: &random)).map { _ in randomName() })
            var after = before.filter { _ in Bool.random(using: &random) }
            for _ in 0..<Int.random(in: 0...10, using: &random) { after.insert(randomName()) }
            let previous = try FileTreeOrdering.arrange(
                before.map { FileEntry(path: path($0), kind: .file) }, previousNames: []
            )
            let arranged = try FileTreeOrdering.arrange(
                after.map { FileEntry(path: path($0), kind: .file) }, previousNames: previous.names
            )
            let sorted = after.sorted(by: FileTreeOrdering.areInIncreasingOrder)
            #expect(arranged.names == sorted)
            for (index, name) in arranged.names.enumerated() {
                #expect(arranged.previousIndices[index].map { previous.names[$0] } == (before.contains(name) ? name : nil))
            }
        }
    }
}

@MainActor
struct FileTreeExpansionStateTests {
    @Test func collapsingParentKeepsDescendantExpansion() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addDirectory("a/b")
        host.addFile("a/b/c.txt")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("a"))))
        await tree.waitForPendingLoads()
        let oldB = try #require(tree.node(at: path("a/b")))
        tree.expand(oldB)
        await tree.waitForPendingLoads()

        let a = try #require(tree.node(at: path("a")))
        tree.collapse(a)
        #expect(tree.expandedPaths == [path("a/b")])
        #expect(a.children == nil)
        #expect(oldB.detachedRevision != nil)

        // 展開し直すと読み直し、配下も展開状態に従って展開する
        tree.expand(a)
        await tree.waitForPendingLoads()
        let newB = try #require(tree.node(at: path("a/b")))
        #expect(newB !== oldB)
        #expect(newB.isExpanded)
        #expect(names(newB) == ["c.txt"])
        #expect(tree.expandedPaths == [path("a"), path("a/b")])
    }

    @Test func restoringExpandsLevelByLevelAndDropsMissingPaths() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addDirectory("a/b")
        host.addDirectory("a/b/c")
        host.addFile("a/b/c/file.txt")
        host.addDirectory("z")
        let tree = FileTree(listing: host)

        tree.restoreExpandedPaths([path("a"), path("a/b"), path("a/b/c"), path("gone"), path("a/gone"), path("a/gone/deeper"), path("z/q")])
        tree.loadRoot()
        await tree.waitForPendingLoads()

        #expect(names(tree.node(at: path("a/b/c"))) == ["file.txt"])
        // z は展開していないので、z/q は確かめられないまま残る
        #expect(tree.expandedPaths == [path("a"), path("a/b"), path("a/b/c"), path("z/q")])
    }

    @Test func relocatingExpansionFollowsInAppRename() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("old")
        host.addDirectory("old/inner")
        host.addFile("old/inner/x.txt")
        host.addDirectory("other")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("old"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("old/inner"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("other"))))
        await tree.waitForPendingLoads()

        // アプリ内の名前変更: 操作の結果で展開状態を付け替え、木は監視の経路で変わる
        host.move("old", to: "new")
        tree.relocateExpandedPaths(for: PathMove(source: path("old"), destination: path("new")))
        #expect(tree.expandedPaths == [path("new"), path("new/inner"), path("other")])
        tree.apply(changes(subtree("old"), subtree("new")))
        await tree.waitForPendingLoads()

        #expect(names(tree.root) == ["new", "other"])
        #expect(tree.node(at: path("new"))?.isExpanded == true)
        #expect(names(tree.node(at: path("new/inner"))) == ["x.txt"])
        #expect(tree.expandedPaths == [path("new"), path("new/inner"), path("other")])
    }

    @Test func relocatingExpandsDestinationThatAlreadyArrived() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("old")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("old"))))
        await tree.waitForPendingLoads()

        // 監視が先に届いて元の展開状態が消えた後でも、移動先が既にあれば展開する
        host.move("old", to: "new")
        tree.apply(changes(subtree("old"), subtree("new")))
        await tree.waitForPendingLoads()
        #expect(tree.node(at: path("new"))?.isExpanded == false)
        tree.restoreExpandedPaths([path("old")])    // 監視より先に付け替えた場合の展開状態を作り直す
        tree.relocateExpandedPaths(for: PathMove(source: path("old"), destination: path("new")))
        await tree.waitForPendingLoads()

        #expect(tree.node(at: path("new"))?.isExpanded == true)
    }
}

@MainActor
struct FileTreeSymbolicLinkTests {
    @Test func linkToDirectoryExpandsThroughLinkPath() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("real")
        host.addFile("real/a.txt")
        host.addDirectoryLink("alias", target: "real")
        let tree = await makeLoadedTree(host)

        let alias = try #require(tree.node(at: path("alias")))
        #expect(alias.isExpandable)
        tree.expand(alias)
        await tree.waitForPendingLoads()
        #expect(names(alias) == ["a.txt"])
        #expect(alias.children?.first?.path == path("alias/a.txt"))
    }

    @Test func linkToAncestorIsNotExpandable() async throws {
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addDirectory("a/b")
        host.addDirectoryLink("a/b/up", target: "a")
        host.addDirectoryLink("a/b/self", target: "a/b")
        host.addDirectoryLink("a/b/root", target: "")
        host.addDirectoryLink("a/b/sibling", target: "c")
        host.addDirectory("c")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("a"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("a/b"))))
        await tree.waitForPendingLoads()

        #expect(tree.node(at: path("a/b/up"))?.isExpandable == false)
        #expect(tree.node(at: path("a/b/self"))?.isExpandable == false)
        #expect(tree.node(at: path("a/b/root"))?.isExpandable == false)
        #expect(tree.node(at: path("a/b/sibling"))?.isExpandable == true)
    }

    @Test func cycleThroughAnotherLinkIsDetected() async throws {
        // l1 → b/c、b/c/l2 → a。a/l1/l2 は論理的な祖先 a の実体を指す
        let host = FakeWorkspaceHost()
        host.addDirectory("a")
        host.addDirectory("b")
        host.addDirectory("b/c")
        host.addDirectoryLink("a/l1", target: "b/c")
        host.addDirectoryLink("b/c/l2", target: "a")
        let tree = await makeLoadedTree(host)
        tree.expand(try #require(tree.node(at: path("a"))))
        await tree.waitForPendingLoads()
        let l1 = try #require(tree.node(at: path("a/l1")))
        #expect(l1.isExpandable)
        tree.expand(l1)
        await tree.waitForPendingLoads()

        #expect(tree.node(at: path("a/l1/l2"))?.isExpandable == false)
    }

    @Test func linksOutsideWorkspaceStopAtDepthLimit() async throws {
        let host = FakeWorkspaceHost()
        var current = "ext"
        host.addDirectoryLink(current, target: nil)
        for _ in 0..<FileTree.maximumLinkDepth {
            current += "/ext"
            host.addDirectoryLink(current, target: nil)
        }
        let tree = await makeLoadedTree(host)

        var node = try #require(tree.node(at: path("ext")))
        var depth = 1
        while node.isExpandable {
            tree.expand(node)
            await tree.waitForPendingLoads()
            node = try #require(node.children?.first)
            depth += 1
        }
        #expect(depth == FileTree.maximumLinkDepth + 1)
    }

    @Test func brokenLinkIsNotExpandable() async {
        let host = FakeWorkspaceHost()
        host.add(FileEntry(path: path("broken"), kind: .symbolicLink(SymbolicLinkTarget(kind: .unresolved))))
        host.add(FileEntry(path: path("file-link"), kind: .symbolicLink(SymbolicLinkTarget(kind: .file, pathInWorkspace: path("x")))))
        let tree = await makeLoadedTree(host)
        #expect(tree.node(at: path("broken"))?.isExpandable == false)
        #expect(tree.node(at: path("file-link"))?.isExpandable == false)
    }
}
