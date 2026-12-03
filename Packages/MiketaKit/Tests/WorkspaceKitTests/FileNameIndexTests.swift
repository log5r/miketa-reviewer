import Foundation
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }
private func subtree(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .subtree) }
private func changes(_ events: FileSystemEvent...) -> WorkspaceChange { .workTree(WorkspaceChangeSet(events)) }

/// ファイル名の索引（設計 2.5。仕様 NAV-01、NFR-04）。
@MainActor
struct FileNameIndexTests {
    /// 作り終えた索引
    private func makeBuiltIndex(_ listing: IndexTestListing) async -> FileNameIndex {
        let index = FileNameIndex(listing: listing)
        index.build()
        await index.waitUntilSettled()
        return index
    }

    private func paths(_ index: FileNameIndex) -> Set<String> {
        Set(index.snapshot.allPaths.map(\.description))
    }

    // MARK: - 対象（NAV-01、計画 8 章 B4）

    @Test func excludesFixedDirectoriesAtAnyDepthAndKeepsDotFiles() async {
        let listing = IndexTestListing()
        listing.addFile("README.md")
        listing.addFile(".gitignore")
        listing.addFile(".github/workflows/ci.yml")
        listing.addFile(".git/HEAD")
        listing.addFile("node_modules/lib/index.js")
        listing.addFile(".build/debug/app")
        listing.addFile("DerivedData/Build/x.o")
        listing.addFile("packages/web/node_modules/react/index.js")
        listing.addFile("packages/web/src/app.ts")
        listing.addFile("Sub/.build/out.txt")
        listing.addFile("Vendor/repo/.git/config")
        listing.addFile("Vendor/repo/main.c")

        let index = await makeBuiltIndex(listing)

        #expect(index.state == .ready)
        #expect(paths(index) == [
            "README.md", ".gitignore", ".github/workflows/ci.yml", "packages/web/src/app.ts", "Vendor/repo/main.c",
        ])
        #expect(index.fileCount == 5)
    }

    @Test func includesLinksToFilesButNotDirectoriesOrOtherItems() async {
        let listing = IndexTestListing()
        listing.addFile("a.txt")
        listing.addLink("link-to-file", to: .file)
        listing.addLink("link-to-directory", to: .directory)
        listing.addLink("broken", to: .unresolved)
        listing.addOther("fifo")
        listing.addDirectory("empty")

        let index = await makeBuiltIndex(listing)

        #expect(paths(index) == ["a.txt", "link-to-file"])
    }

    /// 除外の名前のファイル（ディレクトリでないもの）は対象にする
    @Test func excludesOnlyDirectoriesWithExcludedNames() async {
        let listing = IndexTestListing()
        listing.addFile("docs/node_modules")
        listing.addFile("worktree/.git")

        let index = await makeBuiltIndex(listing)

        #expect(paths(index) == ["docs/node_modules", "worktree/.git"])
    }

    @Test func searchesWhatIsIndexedWhileBuilding() async throws {
        let listing = IndexTestListing(chunkSize: 2)
        listing.addFile("a/alpha.txt")
        listing.addFile("b/beta.txt")
        listing.addFile("c/gamma.txt")
        listing.holdWalk(afterChunks: 2)
        let index = FileNameIndex(listing: listing)

        index.build()
        #expect(index.state == .building)
        await listing.waitUntilWalkHeld()
        await waitUntil { index.fileCount == 1 }

        // 走査の順は a、b、c、a/alpha.txt、b/beta.txt…（2 件ずつ）。止めた時点では alpha だけ
        #expect(index.state == .building)
        #expect(try await index.search("alpha").map(\.path) == [path("a/alpha.txt")])
        #expect(try await index.search("gamma").isEmpty)

        listing.releaseWalk()
        await index.waitUntilSettled()
        #expect(index.state == .ready)
        #expect(try await index.search("gamma").map(\.path) == [path("c/gamma.txt")])
    }

    // MARK: - キャンセル（NFR-04）

    @Test func stopCancelsTheWalkAndKeepsLaterChunksOut() async {
        let listing = IndexTestListing(chunkSize: 2)
        listing.addFile("a/alpha.txt")
        listing.addFile("b/beta.txt")
        listing.addFile("c/gamma.txt")
        listing.holdWalk(afterChunks: 2)
        let index = FileNameIndex(listing: listing)
        index.build()
        await listing.waitUntilWalkHeld()
        await waitUntil { index.fileCount == 1 }

        index.stop()
        // 消費側がやめると、走査の流れが終わる（ホストの内部の Task はキャンセルされる）
        await listing.waitForWalkTermination()
        listing.releaseWalk()
        await index.waitUntilSettled()

        #expect(index.state == .stopped)
        #expect(paths(index) == ["a/alpha.txt"])
        #expect(listing.terminatedWalks == 1)

        // 止めた後の変化は受けない
        listing.addFile("d.txt")
        index.workspaceDidChange(changes(item("d.txt")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["a/alpha.txt"])
    }

    // MARK: - 更新（設計 3.4）

    @Test func itemEventsAddUpdateAndRemoveFiles() async {
        let listing = IndexTestListing()
        listing.addFile("src/old.swift")
        listing.addFile("src/keep.swift")
        let index = await makeBuiltIndex(listing)
        let revision = index.revision

        // 作成
        listing.addFile("src/new.swift")
        index.workspaceDidChange(changes(item("src/new.swift")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["src/old.swift", "src/keep.swift", "src/new.swift"])
        #expect(index.revision > revision)

        // 名前変更（監視からは両側の .item が届く）
        listing.move("src/old.swift", to: "src/renamed.swift")
        index.workspaceDidChange(changes(item("src/old.swift"), item("src/renamed.swift")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["src/keep.swift", "src/new.swift", "src/renamed.swift"])

        // 削除
        listing.remove("src/new.swift")
        index.workspaceDidChange(changes(item("src/new.swift")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["src/keep.swift", "src/renamed.swift"])
        #expect(index.fileCount == 2)
    }

    @Test func subtreeEventsReadTheDirectoryAgain() async {
        let listing = IndexTestListing()
        listing.addFile("lib/a.swift")
        listing.addFile("lib/inner/b.swift")
        listing.addFile("other.txt")
        let index = await makeBuiltIndex(listing)

        // ディレクトリの名前変更（配下のイベントは来ない。ディレクトリの .subtree が両側に届く）
        listing.move("lib", to: "Library")
        index.workspaceDidChange(changes(subtree("lib"), subtree("Library")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["Library/a.swift", "Library/inner/b.swift", "other.txt"])

        // 新しいディレクトリ（中身ごと）
        listing.addFile("added/x.txt")
        listing.addFile("added/node_modules/skip.js")
        index.workspaceDidChange(changes(subtree("added")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["Library/a.swift", "Library/inner/b.swift", "other.txt", "added/x.txt"])

        // 削除したディレクトリ
        listing.remove("Library")
        index.workspaceDidChange(changes(subtree("Library")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["other.txt", "added/x.txt"])
    }

    /// `.item` で届いた新しいディレクトリも中を読む。索引にあるディレクトリ自身の `.item` では読み直さない
    @Test func itemEventForDirectoryWalksOnlyNewDirectories() async {
        let listing = IndexTestListing()
        listing.addFile("known/a.txt")
        let index = await makeBuiltIndex(listing)
        let walks = listing.walkCount

        index.workspaceDidChange(changes(item("known")))
        await index.waitUntilSettled()
        #expect(listing.walkCount == walks)

        listing.addFile("fresh/b.txt")
        index.workspaceDidChange(changes(item("fresh")))
        await index.waitUntilSettled()
        #expect(listing.walkCount == walks + 1)
        #expect(paths(index) == ["known/a.txt", "fresh/b.txt"])

        // ディレクトリがファイルに置き換わった
        listing.remove("fresh")
        listing.addFile("fresh")
        index.workspaceDidChange(changes(item("fresh")))
        await index.waitUntilSettled()
        #expect(paths(index) == ["known/a.txt", "fresh"])
    }

    @Test func ignoresEventsInsideExcludedDirectories() async {
        let listing = IndexTestListing()
        listing.addFile("a.txt")
        let index = await makeBuiltIndex(listing)

        listing.addFile("node_modules/pkg/index.js")
        listing.addFile("deep/.build/x.o")
        index.workspaceDidChange(changes(item("node_modules/pkg/index.js"), subtree("deep/.build"), item("deep/.build/x.o")))
        await index.waitUntilSettled()

        #expect(paths(index) == ["a.txt"])
    }

    @Test func appliesChangesThatArriveWhileBuilding() async {
        let listing = IndexTestListing(chunkSize: 1)
        listing.addFile("a.txt")
        listing.addFile("b.txt")
        listing.holdWalk(afterChunks: 1)
        let index = FileNameIndex(listing: listing)
        index.build()
        await listing.waitUntilWalkHeld()

        // 走査済みの a.txt を消し、新しいファイルを作る
        listing.remove("a.txt")
        listing.addFile("c.txt")
        index.workspaceDidChange(changes(item("a.txt"), item("c.txt")))
        #expect(index.state == .building)

        listing.releaseWalk()
        await index.waitUntilSettled()
        #expect(index.state == .ready)
        #expect(paths(index) == ["b.txt", "c.txt"])
    }

    @Test func ignoresRepositoryChanges() async {
        let listing = IndexTestListing()
        listing.addFile("a.txt")
        let index = await makeBuiltIndex(listing)
        let revision = index.revision

        index.workspaceDidChange(.repository)
        await index.waitUntilSettled()
        #expect(index.revision == revision)
    }

    @Test func unicodeNormalizationOfRenamedNamesStaysOneEntry() async throws {
        let nfd = "が.txt".decomposedStringWithCanonicalMapping
        let nfc = "が.txt".precomposedStringWithCanonicalMapping
        let listing = IndexTestListing()
        listing.addFile(nfd)
        let index = await makeBuiltIndex(listing)

        // 保存された形（NFD）のまま開ける
        let match = try #require(try await index.search("が").first)
        #expect(match.path.name.unicodeScalars.elementsEqual(nfd.unicodeScalars))
        #expect(match.name.unicodeScalars.elementsEqual(nfc.unicodeScalars))

        // NFC の名前で同じファイルの変化が届いても、2 つにならない
        listing.remove(nfd)
        listing.addFile(nfc)
        index.workspaceDidChange(changes(item(nfc)))
        await index.waitUntilSettled()
        #expect(index.fileCount == 1)
    }
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
