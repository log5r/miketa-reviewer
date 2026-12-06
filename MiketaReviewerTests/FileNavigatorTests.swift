import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import UniformTypeIdentifiers
import WorkspaceKit

/// ファイルツリーの画面（仕様 FT-01、FT-05、FT-06、ED-10。設計書 2.5）。一時フォルダを開き、画面には出さない。
@MainActor
final class FileNavigatorTests {
    private let temporaryDirectory: URL
    private var fixtures: [FileNavigatorFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "FileNavigatorTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeFixture(_ files: [String]) async throws -> FileNavigatorFixture {
        let fixture = try await FileNavigatorFixture(files: files, in: temporaryDirectory)
        fixtures.append(fixture)
        return fixture
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private static func preview(_ path: String) -> FileOpenRequest {
        FileOpenRequest(path: WorkspacePath(path)!, presentation: .preview)
    }

    private static func pinned(_ path: String) -> FileOpenRequest {
        FileOpenRequest(path: WorkspacePath(path)!, presentation: .pinned)
    }

    // MARK: - 表示

    @Test func showsTopLevelItemsInFinderOrderWithoutTheRoot() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["b.txt", "a/", "file10.txt", "file2.txt", ".gitignore", ".git/", ".DS_Store"])

        // ドットファイルは出し、.git と .DS_Store は出さない（FT-01）。並びは Finder と同じ
        #expect(fixture.rowPaths == [".gitignore", "a", "b.txt", "file2.txt", "file10.txt"])
        #expect(fixture.outlineView.style == .sourceList)
        #expect(fixture.outlineView.accessibilityIdentifier() == FileNavigatorViewController.outlineAccessibilityIdentifier)
    }

    @Test func expandingAsUserGoesThroughTheModelAndShowsChildren() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/main.swift", "Sources/Core/a.swift", "README.md"])

        await fixture.expandAsUser("Sources")

        #expect(fixture.tree.expandedPaths == [WorkspacePath("Sources")!])
        #expect(fixture.rowPaths == ["README.md", "Sources", "Sources/Core", "Sources/main.swift"])
        let sources: FileTreeNode = try #require(fixture.tree.node(at: WorkspacePath("Sources")!))
        #expect(fixture.outlineView.isItemExpanded(sources))
    }

    @Test func collapsingSelectsTheFolderWhenAChildWasSelected() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/main.swift", "README.md"])
        await fixture.expandAsUser("Sources")
        fixture.select(["Sources/main.swift"])

        let sources = try #require(fixture.tree.node(at: WorkspacePath("Sources")!))
        fixture.outlineView.collapseItem(sources)
        await fixture.settle()

        #expect(fixture.rowPaths == ["README.md", "Sources"])
        #expect(fixture.controller.selectedNodes.map(\.path.description) == ["Sources"])
        #expect(fixture.tree.expandedPaths.isEmpty)
    }

    @Test func rowsCanBeFoundByRelativePath() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/main.swift"])
        await fixture.expandAsUser("Sources")
        fixture.outlineView.layoutSubtreeIfNeeded()

        // 行とセルのビューの識別子はアクセシビリティに出ないので、名前の文字の要素に付ける（設計書 2.5）
        let row = fixture.row(of: "Sources/main.swift")
        let cell = try #require(fixture.outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
        let nameCell = try #require(cell.textField?.cell)
        #expect(nameCell.accessibilityIdentifier() == "Sources/main.swift")
        #expect(nameCell.accessibilityValue() as? String == "main.swift")
    }

    // MARK: - 外部の変化（FT-04）

    @Test func externalChangesInsertAndRemoveRowsKeepingSelection() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "c.txt", "e.txt", "Sources/main.swift"])
        await fixture.expandAsUser("Sources")
        fixture.select(["c.txt", "Sources/main.swift"])

        try FileNavigatorFixture.create("b.txt", in: fixture.folder)
        try FileNavigatorFixture.create("Sources/new.swift", in: fixture.folder)
        try FileManager.default.removeItem(at: fixture.folder.appending(path: "a.txt"))
        await fixture.notifyChange(["b.txt", "Sources/new.swift", "a.txt"])

        #expect(fixture.rowPaths == ["b.txt", "c.txt", "e.txt", "Sources", "Sources/main.swift", "Sources/new.swift"])
        #expect(fixture.controller.selectedNodes.map(\.path.description) == ["c.txt", "Sources/main.swift"])
        // プログラムによる選択の変化と差の反映では、開く要求を出さない
        #expect(fixture.openHandler.requests.isEmpty)
    }

    @Test func removingTheSelectedItemDeselectsIt() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        fixture.select(["b.txt"])

        try FileManager.default.removeItem(at: fixture.folder.appending(path: "b.txt"))
        await fixture.notifyChange(["b.txt"])

        #expect(fixture.rowPaths == ["a.txt"])
        #expect(fixture.controller.selectedNodes.isEmpty)
    }

    /// 見ている位置より上で行が増えても、見ている行は動かない
    @Test func insertingAboveTheVisibleRowsKeepsTheScrollPosition() async throws {
        defer { tearDown() }
        let names = (100..<300).map { "file\($0).txt" }
        let fixture = try await makeFixture(names)
        let outline = fixture.outlineView
        let clipView = try #require(outline.enclosingScrollView?.contentView)
        fixture.window.layoutIfNeeded()
        outline.scrollRowToVisible(150)
        outline.scroll(NSPoint(x: 0, y: outline.rect(ofRow: 120).minY))
        let firstVisible = outline.rows(in: outline.convert(clipView.bounds, from: clipView)).location
        let anchor = try #require(outline.item(atRow: firstVisible + 2) as? FileTreeNode)
        let anchorOffset = outline.rect(ofRow: firstVisible + 2).minY - clipView.bounds.minY

        for name in ["file000.txt", "file001.txt", "file002.txt"] {
            try FileNavigatorFixture.create(name, in: fixture.folder)
        }
        await fixture.notifyChange(["file000.txt", "file001.txt", "file002.txt"])

        let row = outline.row(forItem: anchor)
        #expect(row == firstVisible + 5)
        #expect(abs(outline.rect(ofRow: row).minY - clipView.bounds.minY - anchorOffset) < 1)
    }

    // MARK: - 開く要求（FT-01、ED-10）

    @Test func singleClickRequestsPreviewAndDoubleClickRequestsPinned() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        let row = fixture.row(of: "b.txt")
        fixture.select(["b.txt"])

        fixture.controller.handleClick(onRow: row)
        fixture.controller.handleDoubleClick(onRow: row)

        #expect(fixture.openHandler.requests == [Self.preview("b.txt"), Self.pinned("b.txt")])
    }

    @Test func clickOnFolderDoesNotOpenAndDoubleClickExpandsIt() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/main.swift"])
        let row = fixture.row(of: "Sources")
        fixture.select(["Sources"])

        fixture.controller.handleClick(onRow: row)
        fixture.controller.handleDoubleClick(onRow: row)
        await fixture.settle()

        #expect(fixture.openHandler.requests.isEmpty)
        #expect(fixture.rowPaths == ["Sources", "Sources/main.swift"])

        fixture.controller.handleDoubleClick(onRow: row)
        await fixture.settle()
        #expect(fixture.rowPaths == ["Sources"])
    }

    @Test func clickWithMultipleSelectionDoesNotOpen() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        fixture.select(["a.txt", "b.txt"])

        fixture.controller.handleClick(onRow: fixture.row(of: "b.txt"))

        #expect(fixture.openHandler.requests.isEmpty)
    }

    @Test func fifoDoesNotOpen() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])
        let fifo = fixture.folder.appending(path: "pipe").path(percentEncoded: false)
        #expect(mkfifo(fifo, 0o600) == 0)
        await fixture.notifyChange(["pipe"])
        fixture.select(["pipe"])

        fixture.controller.handleClick(onRow: fixture.row(of: "pipe"))
        fixture.controller.handleDoubleClick(onRow: fixture.row(of: "pipe"))

        #expect(fixture.openHandler.requests.isEmpty)
    }

    @Test func commandDownArrowOpensSelectedFilesPinned() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt", "Sources/"])
        fixture.select(["a.txt", "b.txt", "Sources"])

        fixture.outlineView.keyDown(with: KeyEvents.downArrow(modifiers: .command, window: fixture.window))

        // ⌘↓ は末尾への移動でなく、ファイルを表示順に固定で開く。フォルダは開かない
        #expect(fixture.openHandler.requests == [Self.pinned("a.txt"), Self.pinned("b.txt")])
        #expect(fixture.controller.selectedNodes.count == 3)
    }

    /// 矢印キーで選択を移すと、キーを離して選択が止まってからプレビューの要求を出す（8 章 E1）
    @Test func arrowKeySelectionRequestsPreviewAfterKeyIsReleased() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt", "c.txt"])
        // 離したことの代わりの時間切れ（keyUpTimeout）では出ないように、長くしておく。
        // CI では、並行するテストでメインアクターが混み、1 回の待ちが 10 秒を超えることがある
        fixture.controller.settling = KeyboardSelectionSettling(releaseDelay: .milliseconds(20), keyUpTimeout: .seconds(3600))
        fixture.window.makeFirstResponder(fixture.outlineView)
        fixture.select(["a.txt"])

        fixture.outlineView.keyDown(with: KeyEvents.downArrow(window: fixture.window))
        #expect(fixture.controller.selectedNodes.map(\.path.description) == ["b.txt"])
        // 押している間は出さない
        try await Task.sleep(for: .milliseconds(150))
        #expect(fixture.openHandler.requests.isEmpty)

        fixture.controller.handleMonitoredKeyEvent(KeyEvents.downArrow(.keyUp, window: fixture.window))
        // 離したことを受け取り、離してからの間（releaseDelay）で出す待ちに変わった
        try #require(fixture.controller.settling.isPending)
        try #require(fixture.controller.settling.heldKeyCode == nil)
        // 時間で区切らず、待ちのタスクが終わるのを待つ。時間で区切ると、メインアクターが混んだときに、
        // 要求を出す仕事が並んでいるうちに時間切れと判定してしまう（CI で 10 秒の待ちが切れた）
        await fixture.settleKeyboardSelection()
        #expect(fixture.openHandler.requests == [Self.preview("b.txt")])
    }

    @Test func clickCancelsPendingKeyboardPreview() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt", "c.txt"])
        fixture.controller.settling = KeyboardSelectionSettling(releaseDelay: .milliseconds(20), keyUpTimeout: .milliseconds(50))
        fixture.select(["a.txt"])
        fixture.outlineView.keyDown(with: KeyEvents.downArrow(window: fixture.window))

        fixture.select(["c.txt"])
        fixture.controller.handleClick(onRow: fixture.row(of: "c.txt"))
        try await Task.sleep(for: .milliseconds(150))

        #expect(fixture.openHandler.requests == [Self.preview("c.txt")])
    }

    // MARK: - コマンド（FT-05）

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "", action: action, keyEquivalent: "")
    }

    private static let fileCommands = [
        #selector(FileNavigatorViewController.showInFinder(_:)),
        #selector(FileNavigatorViewController.copyPath(_:)),
        #selector(FileNavigatorViewController.copyRelativePath(_:)),
        #selector(FileNavigatorViewController.toggleQuickLook(_:)),
    ]

    @Test func commandsAreDisabledWithoutSelection() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])

        for action in Self.fileCommands + [#selector(FileNavigatorViewController.openInTab(_:))] {
            #expect(!fixture.controller.validateMenuItem(menuItem(action)), "\(action)")
        }
    }

    @Test func commandsAreEnabledForSingleAndMultipleSelection() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt", "Sources/"])

        for selection in [["a.txt"], ["a.txt", "b.txt"], ["Sources"], ["a.txt", "Sources"]] {
            fixture.select(selection)
            for action in Self.fileCommands {
                #expect(fixture.controller.validateMenuItem(menuItem(action)), "\(action) with \(selection)")
            }
        }
    }

    @Test func openInTabNeedsAFileInTheSelection() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/"])
        let openInTab = menuItem(#selector(FileNavigatorViewController.openInTab(_:)))

        fixture.select(["Sources"])
        #expect(!fixture.controller.validateMenuItem(openInTab))
        fixture.select(["Sources", "a.txt"])
        #expect(fixture.controller.validateMenuItem(openInTab))
    }

    @Test func copyPathWritesAbsolutePathsInDisplayOrderSeparatedByNewlines() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["b.txt", "a.txt", "日本語/ファイル.txt"])
        await fixture.expandAsUser("日本語")
        fixture.select(["日本語/ファイル.txt", "a.txt"])

        fixture.controller.copyPath(nil)

        let root = fixture.controller.locator.rootPath
        #expect(fixture.pasteboard.string(forType: .string) == "\(root)/a.txt\n\(root)/日本語/ファイル.txt")
        // ルートは正規化したパス（一時ディレクトリの /var は /private/var になる）
        #expect(root == (try WorkspaceID.normalizedPath(of: fixture.folder)))
    }

    @Test func copyRelativePathWritesWorkspaceRelativePaths() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/main.swift", "README.md"])
        await fixture.expandAsUser("Sources")
        fixture.select(["README.md", "Sources", "Sources/main.swift"])

        fixture.controller.copyRelativePath(nil)

        #expect(fixture.pasteboard.string(forType: .string) == "README.md\nSources\nSources/main.swift")
    }

    @Test func showInFinderRevealsAllTargets() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/"])
        fixture.select(["a.txt", "Sources"])

        fixture.controller.showInFinder(nil)

        let root = fixture.controller.locator.rootPath
        #expect(fixture.revealedURLs.map { $0.map { $0.path(percentEncoded: false) } } == [["\(root)/a.txt", "\(root)/Sources"]])
    }

    @Test func commandsWithoutSelectionDoNothing() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])
        fixture.pasteboard.clearContents()
        fixture.pasteboard.setString("unchanged", forType: .string)

        fixture.controller.copyPath(nil)
        fixture.controller.showInFinder(nil)

        #expect(fixture.pasteboard.string(forType: .string) == "unchanged")
        #expect(fixture.revealedURLs.isEmpty)
    }

    @Test func contextMenuUsesTheSameSelectorsAsTheMainMenu() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])
        let menu = try #require(fixture.outlineView.menu)
        let actions = menu.items.compactMap(\.action)

        #expect(actions == [
            #selector(FileNavigatorViewController.openInTab(_:)),
            Self.fileCommands[0], Self.fileCommands[3],
            #selector(FileNavigatorViewController.createFile(_:)), #selector(FileNavigatorViewController.createFolder(_:)),
            #selector(FileNavigatorViewController.renameFileItem(_:)), #selector(FileNavigatorViewController.duplicateFileItems(_:)),
            #selector(FileNavigatorViewController.moveFileItemsToTrash(_:)),
            // 編集メニューの「コピー」「ペースト」と同じ標準のセレクタ（T24。計画 8.3 の G57）
            #selector(NSText.copy(_:)), #selector(NSText.paste(_:)),
            Self.fileCommands[1], Self.fileCommands[2],
            // エージェントの入力欄への参照（FT-07。T66）
            #selector(FileNavigatorViewController.addToAgentContext(_:)),
        ])
        #expect(menu.items.first?.title == FileCommandTitles.openInTab)
        // 区切りでまとめる（Finder・Xcode と同じく、種類ごとの塊）
        let groups = menu.items.split(whereSeparator: \.isSeparatorItem).map { $0.map(\.title) }
        #expect(groups == [
            [FileCommandTitles.openInTab],
            [FileCommandTitles.showInFinder, FileCommandTitles.quickLook],
            [FileCommandTitles.newFile, FileCommandTitles.newFolder],
            [FileCommandTitles.rename, FileCommandTitles.duplicate, FileCommandTitles.moveToTrash],
            [FileCommandTitles.copy, FileCommandTitles.paste],
            [FileCommandTitles.copyPath, FileCommandTitles.copyRelativePath],
            [AgentStrings.addToAgentContext],
        ])
        #expect(menu.items.filter { $0.action != nil }.allSatisfy { $0.target === fixture.controller })
    }
}

/// パスのコピーの文字列（FT-05）と、手元のパスの作り方。
@MainActor
struct FileTreePathTextTests {
    private let locator = WorkspaceFileLocator(rootPath: "/Users/example/Project")

    @Test func absolutePathJoinsRootAndRelativePath() {
        #expect(locator.absolutePath(for: WorkspacePath("Sources/main.swift")!) == "/Users/example/Project/Sources/main.swift")
        #expect(locator.absolutePath(for: .root) == "/Users/example/Project")
    }

    @Test func rootAtFileSystemRootDoesNotDoubleTheSlash() {
        let locator = WorkspaceFileLocator(rootPath: "/")
        #expect(locator.absolutePath(for: WorkspacePath("etc/hosts")!) == "/etc/hosts")
    }

    /// 名前の Unicode 正規化は、一覧が返した形のまま保つ（URL を通さない。設計書 3.5）
    @Test func keepsTheNormalizationFormOfNames() {
        let composed = "\u{304C}.txt"           // が（NFC）
        let decomposed = "\u{304B}\u{3099}.txt" // か + 濁点（NFD）
        let text = FileTreePathText.absolutePaths([WorkspacePath(decomposed)!, WorkspacePath(composed)!], locator: locator)
        let expected = "/Users/example/Project/\(decomposed)\n/Users/example/Project/\(composed)"
        #expect(text.unicodeScalars.elementsEqual(expected.unicodeScalars))
        #expect(FileTreePathText.relativePaths([WorkspacePath(decomposed)!]).unicodeScalars.elementsEqual(decomposed.unicodeScalars))
    }

    @Test func multiplePathsAreSeparatedByNewlinesWithoutTrailingNewline() {
        let paths = [WorkspacePath("a.txt")!, WorkspacePath("dir/b.txt")!]
        #expect(FileTreePathText.relativePaths(paths) == "a.txt\ndir/b.txt")
        #expect(FileTreePathText.absolutePaths(paths, locator: locator) == "/Users/example/Project/a.txt\n/Users/example/Project/dir/b.txt")
        #expect(FileTreePathText.relativePaths([]) == "")
    }
}

/// キーボードのコマンドの判定（FT-06）。
@MainActor
struct FileTreeKeyCommandTests {
    @Test func spaceTogglesQuickLook() {
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.space()) == .toggleQuickLook)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.key(.keyDown, characters: " ", keyCode: 49, modifiers: .command)) == nil)
    }

    @Test func commandDownArrowOpensInTab() {
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.downArrow(modifiers: .command)) == .openInTab)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.downArrow()) == nil)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.downArrow(modifiers: [.command, .shift])) == nil)
    }

    /// Return と Enter は名前の編集（T14。Finder と同じ）。修飾キー付きは扱わない
    @Test func returnRenames() {
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.returnKey()) == .rename)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.enter()) == .rename)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.returnKey(modifiers: .command)) == nil)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.returnKey(modifiers: .shift)) == nil)
    }

    /// ⌘⌫ はゴミ箱に入れる（T14。Finder と同じ）。⌫ だけ、⌥⌫ は扱わない
    @Test func commandDeleteMovesToTrash() {
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.delete(modifiers: .command)) == .moveToTrash)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.delete()) == nil)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.delete(modifiers: .option)) == nil)
        #expect(FileTreeKeyCommand(keyDown: KeyEvents.delete(modifiers: [.command, .shift])) == nil)
    }
}

/// アイコンの種類（FT-01）。ディスクを読まずに、名前と種類から決める
@MainActor
struct FileTreeIconProviderTests {
    private func entry(_ name: String, _ kind: FileKind) -> FileEntry {
        FileEntry(path: WorkspacePath(name)!, kind: kind)
    }

    @Test func typesComeFromNameAndKind() {
        #expect(FileTreeIconProvider.contentType(of: entry("Sources", .directory)) == .folder)
        #expect(FileTreeIconProvider.contentType(of: entry("Example.app", .directory)).conforms(to: .applicationBundle))
        #expect(FileTreeIconProvider.contentType(of: entry("main.swift", .file)).conforms(to: .swiftSource))
        #expect(FileTreeIconProvider.contentType(of: entry("Makefile", .file)) == .data)
        #expect(FileTreeIconProvider.contentType(of: entry(".gitignore", .file)) == .data)
        #expect(FileTreeIconProvider.contentType(of: entry("pipe", .other)) == .item)
        #expect(FileTreeIconProvider.contentType(of: entry("link", .symbolicLink(SymbolicLinkTarget(kind: .directory)))) == .folder)
        #expect(FileTreeIconProvider.contentType(of: entry("broken", .symbolicLink(SymbolicLinkTarget(kind: .unresolved)))) == .symbolicLink)
    }

    @Test func iconsAreCachedPerType() {
        let provider = FileTreeIconProvider()
        let first = provider.icon(for: entry("a.swift", .file))
        let second = provider.icon(for: entry("b.SWIFT", .file))
        _ = provider.icon(for: entry("Sources", .directory))
        _ = provider.icon(for: entry("Tests", .directory))

        #expect(first === second)
        #expect(provider.cachedIconCount == 2)
    }
}
