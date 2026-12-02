import AppKit
import Foundation
@testable import MiketaReviewer
import Testing

/// 最近のフォルダの一覧、表示の項目、ファイル > 最近使った項目を開く（WS-01、WS-04。設計書 2.2）。
///
/// ユーザーの最近使った項目（`NSDocumentController`）には触れない。一覧はメモリか一時ディレクトリのファイルに置く。
@MainActor
final class RecentFoldersTests {
    private let temporaryDirectory: URL

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "RecentFoldersTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeFolder(_ relativePath: String) throws -> URL {
        let url = temporaryDirectory.appending(path: relativePath, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func paths(_ urls: [URL]) -> [String] {
        urls.map(InMemoryRecentFolderStore.comparisonKey(of:))
    }

    // MARK: - 一覧（メモリ）

    @Test func notingPutsFolderFirstAndMovesExistingOne() {
        let store = InMemoryRecentFolderStore()
        store.noteFolder(URL(filePath: "/tmp/A", directoryHint: .isDirectory))
        store.noteFolder(URL(filePath: "/tmp/B", directoryHint: .isDirectory))
        store.noteFolder(URL(filePath: "/tmp/A/", directoryHint: .isDirectory))

        #expect(paths(store.folderURLs) == ["/tmp/A", "/tmp/B"])
        #expect(store.folderURLs.allSatisfy { $0.hasDirectoryPath })
    }

    @Test func keepsAtMostMaximumCount() {
        let store = InMemoryRecentFolderStore(maximumCount: 3)
        for name in ["A", "B", "C", "D"] {
            store.noteFolder(URL(filePath: "/tmp/\(name)", directoryHint: .isDirectory))
        }
        #expect(paths(store.folderURLs) == ["/tmp/D", "/tmp/C", "/tmp/B"])
    }

    @Test func initialListKeepsOrderAndDropsDuplicates() {
        let store = InMemoryRecentFolderStore(folderURLs: [
            URL(filePath: "/tmp/A"), URL(filePath: "/tmp/B"), URL(filePath: "/tmp/A/"),
        ])
        #expect(paths(store.folderURLs) == ["/tmp/A", "/tmp/B"])
    }

    @Test func clearEmptiesTheList() {
        let store = InMemoryRecentFolderStore(folderURLs: [URL(filePath: "/tmp/A")])
        store.clear()
        #expect(store.folderURLs.isEmpty)
    }

    // MARK: - 一覧（ファイル。UI テスト用）

    @Test func fileStoreReadsWhatItWrote() throws {
        let file = temporaryDirectory.appending(path: "recent-folders.json")
        let store = FileRecentFolderStore(fileURL: file)
        store.noteFolder(URL(filePath: "/tmp/A", directoryHint: .isDirectory))
        store.noteFolder(URL(filePath: "/tmp/B", directoryHint: .isDirectory))

        let reread = FileRecentFolderStore(fileURL: file)
        #expect(paths(reread.folderURLs) == ["/tmp/B", "/tmp/A"])
        let written = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
        #expect(written == ["/tmp/B", "/tmp/A"])
    }

    /// UI テストは、パスの JSON の配列を書いてから起動する（`UITestLaunch`）
    @Test func fileStoreReadsJSONArrayOfPaths() throws {
        let file = temporaryDirectory.appending(path: "recent-folders.json")
        try Data(#"["/tmp/Newer", "/tmp/Older/", "relative/ignored"]"#.utf8).write(to: file)

        let store = FileRecentFolderStore(fileURL: file)

        #expect(paths(store.folderURLs) == ["/tmp/Newer", "/tmp/Older"])
    }

    @Test func fileStoreStartsEmptyWhenFileIsMissingOrBroken() throws {
        let missing = FileRecentFolderStore(fileURL: temporaryDirectory.appending(path: "missing.json"))
        #expect(missing.folderURLs.isEmpty)

        let broken = temporaryDirectory.appending(path: "broken.json")
        try Data("{not json".utf8).write(to: broken)
        #expect(FileRecentFolderStore(fileURL: broken).folderURLs.isEmpty)
    }

    @Test func fileStoreClearWritesEmptyList() throws {
        let file = temporaryDirectory.appending(path: "recent-folders.json")
        let store = FileRecentFolderStore(fileURL: file)
        store.noteFolder(URL(filePath: "/tmp/A", directoryHint: .isDirectory))
        store.clear()
        #expect(FileRecentFolderStore(fileURL: file).folderURLs.isEmpty)
    }

    // MARK: - 表示の項目

    /// 存在しないフォルダとファイルは出さない。記録からは消さない
    @Test func itemsSkipMissingFoldersAndFiles() throws {
        let existing = try makeFolder("Existing")
        let missing = temporaryDirectory.appending(path: "Missing", directoryHint: .isDirectory)
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data().write(to: file)
        let store = InMemoryRecentFolderStore(folderURLs: [missing, existing, file])

        let items = RecentFolderItem.items(from: store.folderURLs)

        #expect(items.map(\.name) == ["Existing"])
        #expect(store.folderURLs.count == 3)
    }

    @Test func itemsFollowSymbolicLinkToFolder() throws {
        let folder = try makeFolder("Target")
        let link = temporaryDirectory.appending(path: "Link", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        #expect(RecentFolderItem.items(from: [link]).map(\.name) == ["Link"])
    }

    @Test func itemsAreInStoredOrderWithoutDuplicates() throws {
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let items = RecentFolderItem.items(from: [b, a, b])
        #expect(items.map(\.name) == ["B", "A"])
    }

    /// 表示名が重なるときだけ、親フォルダの名前を添える
    @Test func duplicateNamesGetParentName() throws {
        let first = try makeFolder("Work/App")
        let second = try makeFolder("Personal/App")
        let other = try makeFolder("Other")

        let items = RecentFolderItem.items(from: [first, second, other])

        #expect(items.map(\.parentName) == ["Work", "Personal", nil])
        #expect(items[0].menuTitle == String(localized: "\("App") — \("Work")"))
        #expect(items[2].menuTitle == "Other")
    }

    @Test func pathIsAbbreviatedUnderHome() {
        #expect(RecentFolderItem.abbreviate("/Users/me/Projects/App/", homeDirectory: "/Users/me") == "~/Projects/App")
        #expect(RecentFolderItem.abbreviate("/Users/me", homeDirectory: "/Users/me/") == "~")
        #expect(RecentFolderItem.abbreviate("/Users/meme/App", homeDirectory: "/Users/me") == "/Users/meme/App")
        #expect(RecentFolderItem.abbreviate("/Volumes/Disk/App", homeDirectory: "/Users/me") == "/Volumes/Disk/App")
    }

    @Test func itemsUseInjectedChecks() {
        let urls = [URL(filePath: "/x/One", directoryHint: .isDirectory), URL(filePath: "/x/Two", directoryHint: .isDirectory)]
        let items = RecentFolderItem.items(
            from: urls,
            isExistingFolder: { $0.lastPathComponent == "Two" },
            displayName: { $0.lastPathComponent.uppercased() },
            homeDirectory: "/x"
        )
        #expect(items == [RecentFolderItem(url: urls[1], name: "TWO", parentName: nil, abbreviatedPath: "~/Two")])
    }

    // MARK: - ファイル > 最近使った項目を開く

    @Test func menuListsFoldersThenClearMenu() throws {
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let menu = NSMenu()
        let controller = RecentFoldersMenuController(store: InMemoryRecentFolderStore(folderURLs: [b, a]))

        controller.menuNeedsUpdate(menu)

        #expect(menu.items.map(\.title) == ["B", "A", "", RecentFoldersMenuController.clearMenuTitle])
        #expect(menu.items[2].isSeparatorItem)
        #expect(menu.items[0].action == #selector(AppDelegate.openRecentFolder(_:)))
        #expect((menu.items[0].representedObject as? URL).map(InMemoryRecentFolderStore.comparisonKey(of:))
            == InMemoryRecentFolderStore.comparisonKey(of: b))
        #expect(menu.items[0].image != nil)
        #expect(menu.items.last?.action == #selector(AppDelegate.clearRecentFolders(_:)))
        #expect(menu.items.allSatisfy { $0.target == nil && $0.keyEquivalent.isEmpty })
    }

    @Test func menuIsRebuiltEachTimeItOpens() throws {
        let a = try makeFolder("A")
        let store = InMemoryRecentFolderStore()
        let menu = NSMenu()
        let controller = RecentFoldersMenuController(store: store)

        controller.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == [RecentFoldersMenuController.clearMenuTitle])

        store.noteFolder(a)
        controller.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["A", "", RecentFoldersMenuController.clearMenuTitle])
    }

    @Test func menuSkipsMissingFolders() throws {
        let missing = temporaryDirectory.appending(path: "Missing", directoryHint: .isDirectory)
        let menu = NSMenu()
        RecentFoldersMenuController(store: InMemoryRecentFolderStore(folderURLs: [missing])).menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == [RecentFoldersMenuController.clearMenuTitle])
    }

    @Test func fileMenuHasOpenRecentAfterOpen() throws {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let fileMenu = try #require(mainMenu.menu.items[1].submenu)
        let openIndex = try #require(fileMenu.items.firstIndex { $0.action == #selector(AppDelegate.openFolder(_:)) })

        let openRecent = fileMenu.items[openIndex + 1]
        #expect(openRecent.submenu === mainMenu.openRecentMenu)
        #expect(openRecent.title == String(localized: "Open Recent"))
        #expect(mainMenu.openRecentMenu.items.map(\.action) == [#selector(AppDelegate.clearRecentFolders(_:))])
    }

    /// 起動時に、ファイル > 最近使った項目を開く の中身を作る controller がつながっている。
    @Test func openRecentMenuHasDelegateAtLaunch() throws {
        let mainMenu = try #require(NSApplication.shared.mainMenu)
        let fileMenu = try #require(mainMenu.items[1].submenu)
        let openRecent = try #require(fileMenu.items.first { $0.title == String(localized: "Open Recent") }?.submenu)
        #expect(openRecent.delegate is RecentFoldersMenuController)
    }

    // MARK: - メニューの有効・無効（AppDelegate）

    @Test func clearMenuIsEnabledOnlyWhenListHasFolders() {
        let delegate = AppDelegate(configuration: AppLaunchConfiguration(isUnitTestHost: true, debugOptions: DebugLaunchOptions()))
        let item = NSMenuItem(title: "", action: #selector(AppDelegate.clearRecentFolders(_:)), keyEquivalent: "")

        #expect(!delegate.validateMenuItem(item))
        delegate.services.recentFolders.noteFolder(URL(filePath: "/tmp/A", directoryHint: .isDirectory))
        #expect(delegate.validateMenuItem(item))
        delegate.clearRecentFolders(item)
        #expect(delegate.services.recentFolders.folderURLs.isEmpty)
        #expect(!delegate.validateMenuItem(item))
    }

    // MARK: - 起動のしかたによる一覧の切り替え（設計書 10.2）

    @Test func recentFoldersFileArgument() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaRecentFoldersFile", "/tmp/Test/recent-folders.json"])
        #expect(options.recentFoldersFile == URL(filePath: "/tmp/Test/recent-folders.json", directoryHint: .notDirectory))
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaRecentFoldersFile", "relative.json"]).recentFoldersFile == nil)
    }

    /// ユニットテストのホストは、起動引数があってもメモリの上だけの一覧を使う（ユーザーの最近使った項目に触れない）
    @Test func unitTestHostUsesInMemoryList() {
        var options = DebugLaunchOptions()
        options.recentFoldersFile = temporaryDirectory.appending(path: "recent-folders.json")
        let configuration = AppLaunchConfiguration(isUnitTestHost: true, debugOptions: options)
        #expect(configuration.makeRecentFolderStore() is InMemoryRecentFolderStore)
        #expect(AppLaunchConfiguration(isUnitTestHost: true, debugOptions: DebugLaunchOptions()).makeRecentFolderStore()
            is InMemoryRecentFolderStore)
    }

    @Test func recentFoldersFileArgumentSelectsFileList() throws {
        var options = DebugLaunchOptions()
        let file = temporaryDirectory.appending(path: "recent-folders.json")
        options.recentFoldersFile = file
        let store = try #require(AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options).makeRecentFolderStore()
            as? FileRecentFolderStore)
        #expect(store.fileURL == file)
    }

    /// 通常の起動はユーザーの最近使った項目を使う（作るだけで、読み書きはしない）
    @Test func normalLaunchUsesSystemList() {
        let configuration = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions())
        #expect(configuration.makeRecentFolderStore() is SystemRecentFolderStore)
    }

    /// ホストのアプリの一覧は、メモリの上だけのもの
    @Test func hostAppUsesInMemoryList() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.services.recentFolders is InMemoryRecentFolderStore)
    }
}
