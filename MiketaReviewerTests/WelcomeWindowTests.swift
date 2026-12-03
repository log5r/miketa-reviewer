import AppKit
import Foundation
@testable import MiketaReviewer
import Testing

/// ウェルカムウィンドウのモデル、ドロップ、ウィンドウの作り（WS-01、WS-04。設計書 2.2）。ウィンドウは画面に出さない。
@MainActor
final class WelcomeWindowTests {
    private let temporaryDirectory: URL
    /// 開こうとしたフォルダ（呼ばれた順）
    private var openedFolders: [[URL]] = []
    private var openPanelCount = 0

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "WelcomeWindowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeModel(store: any RecentFolderStore) -> WelcomeModel {
        WelcomeModel(
            store: store,
            openFolders: { [unowned self] urls in openedFolders.append(urls) },
            showOpenPanel: { [unowned self] in openPanelCount += 1 }
        )
    }

    private func key(_ url: URL) -> String {
        InMemoryRecentFolderStore.comparisonKey(of: url)
    }

    // MARK: - モデル

    /// 最近のフォルダのうち存在するものを並べ、先頭を選んでおく（矢印と Return ですぐ操作できる）
    @Test func listsExistingRecentFoldersAndSelectsFirst() throws {
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let missing = temporaryDirectory.appending(path: "Missing", directoryHint: .isDirectory)
        let model = makeModel(store: InMemoryRecentFolderStore(folderURLs: [missing, b, a]))

        #expect(model.recentFolders.map(\.name) == ["B", "A"])
        #expect(model.selection == model.recentFolders.first?.id)
    }

    @Test func emptyListHasNoSelection() {
        let model = makeModel(store: InMemoryRecentFolderStore())
        #expect(model.recentFolders.isEmpty)
        #expect(model.selection == nil)
    }

    @Test func openingSelectedFolderOpensItsURL() throws {
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let model = makeModel(store: InMemoryRecentFolderStore(folderURLs: [b, a]))

        model.selection = model.recentFolders[1].id
        model.openSelectedFolder()

        #expect(openedFolders.map { $0.map(key) } == [[key(a)]])
    }

    @Test func openingRecentFolderByIDOpensItsURL() throws {
        let a = try makeFolder("A")
        let model = makeModel(store: InMemoryRecentFolderStore(folderURLs: [a]))

        model.openRecentFolder(id: model.recentFolders[0].id)
        model.openRecentFolder(id: "/no/such/item")

        #expect(openedFolders.map { $0.map(key) } == [[key(a)]])
    }

    /// 一覧を読み直すと、選んでいたフォルダが残っていればそのまま、消えていれば先頭を選ぶ
    @Test func reloadKeepsSelectionWhenPossible() throws {
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let store = InMemoryRecentFolderStore(folderURLs: [b, a])
        let model = makeModel(store: store)
        model.selection = model.recentFolders[1].id

        let c = try makeFolder("C")
        store.noteFolder(c)
        model.reload()
        #expect(model.recentFolders.map(\.name) == ["C", "B", "A"])
        #expect(model.recentFolders.first { $0.id == model.selection }?.name == "A")

        try FileManager.default.removeItem(at: a)
        model.reload()
        #expect(model.recentFolders.map(\.name) == ["C", "B"])
        #expect(model.recentFolders.first { $0.id == model.selection }?.name == "C")
    }

    @Test func droppedFoldersAreOpenedTogether() throws {
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let model = makeModel(store: InMemoryRecentFolderStore())

        model.openDroppedFolders([a, b])
        model.openDroppedFolders([])

        #expect(openedFolders.map { $0.map(key) } == [[key(a), key(b)]])
    }

    @Test func chooseFolderShowsOpenPanel() {
        let model = makeModel(store: InMemoryRecentFolderStore())
        model.chooseFolder()
        #expect(openPanelCount == 1)
        #expect(openedFolders.isEmpty)
    }

    // MARK: - ドロップ（WS-01）

    /// ドロップで受け付けるのはフォルダだけ。ファイルとファイルでない URL は除く
    @Test func dropAcceptsOnlyFolders() throws {
        let folder = try makeFolder("Folder")
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data().write(to: file)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("WelcomeWindowTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL, folder as NSURL, URL(string: "https://example.com/")! as NSURL])
        #expect(FolderDropView.folderURLs(on: pasteboard).map(key) == [key(folder)])

        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])
        #expect(FolderDropView.folderURLs(on: pasteboard).isEmpty)
    }

    @Test func dropViewRegistersForFileURLsAndHostsContent() {
        let content = NSView()
        let dropView = FolderDropView(content: content)
        #expect(dropView.registeredDraggedTypes.contains(.fileURL))
        #expect(content.superview === dropView)
    }

    // MARK: - ウィンドウ

    @Test func windowIsIdentifiedAndNotRestored() throws {
        let controller = WelcomeWindowController(model: makeModel(store: InMemoryRecentFolderStore()), appName: "MiketaReviewer")
        let window = try #require(controller.window)

        #expect(window.accessibilityIdentifier() == WelcomeWindowController.windowIdentifier)
        #expect(window.title == WelcomeStrings.windowTitle(appName: "MiketaReviewer"))
        #expect(!window.isRestorable)
        #expect(window.tabbingMode == .disallowed)
        #expect(window.styleMask.contains(.closable))
        #expect(!window.styleMask.contains(.resizable))
        #expect(!window.isReleasedWhenClosed)
        #expect(window.contentView is FolderDropView)
        #expect(window.frame.size == WelcomeWindowController.contentSize)
        #expect(window.contentView?.frame.size == WelcomeWindowController.contentSize)
        #expect(!window.isVisible)
    }

    @Test func versionText() {
        #expect(WelcomeStrings.versionText(version: "1.2", build: "34") == String(localized: "Version \("1.2") (\("34"))"))
        #expect(WelcomeStrings.versionText(version: "1.2", build: nil) == String(localized: "Version \("1.2")"))
        #expect(WelcomeStrings.versionText(version: nil, build: "34") == nil)
    }

    // MARK: - メニュー

    /// ウィンドウ > MiketaReviewer へようこそ（⇧⌘1）
    @Test func windowMenuShowsWelcomeWindowWithShiftCommand1() throws {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let item = try #require(mainMenu.windowsMenu.items.first { $0.action == #selector(AppDelegate.showWelcomeWindow(_:)) })
        #expect(item.title == WelcomeStrings.windowTitle(appName: "MiketaReviewer"))
        #expect(item.keyEquivalent == "1")
        #expect(item.keyEquivalentModifierMask == [.command, .shift])
        #expect(item.target == nil)
    }
}
