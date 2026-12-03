import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ツリーでの移動とコピー＆ペースト（T15。仕様 FT-02、FT-08、WS-01、ED-04。設計書 2.5 の「移動とコピー＆ペースト」）。
///
/// 一時フォルダを開き、画面には出さない。マウスでドラッグせず、偽の `NSDraggingInfo` でデータソースの
/// `validateDrop`・`acceptDrop` を呼ぶ（設計書 10.2）。ペーストボードはテストごとの名前つきのもので、一般のペーストボードに
/// 触れない。セッションは監視しないので、動かした項目の行は `notifyChange` で監視から届いたときと同じく渡す
@MainActor
final class FileTransferTests {
    private let temporaryDirectory: URL
    private var fixtures: [FileNavigatorFixture] = []
    private var pasteboards: [NSPasteboard] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "FileTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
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
        pasteboards.forEach { $0.releaseGlobally() }
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    private func exists(_ relative: String, in fixture: FileNavigatorFixture) -> Bool {
        FileManager.default.fileExists(atPath: fixture.folder.appending(path: relative).path(percentEncoded: false))
    }

    private func contents(_ relative: String, in fixture: FileNavigatorFixture) -> String? {
        FileManager.default.contents(atPath: fixture.folder.appending(path: relative).path(percentEncoded: false))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func selectedPaths(_ fixture: FileNavigatorFixture) -> [String] {
        fixture.controller.selectedNodes.map(\.path.description)
    }

    private func node(_ relative: String, in fixture: FileNavigatorFixture) throws -> FileTreeNode {
        try #require(fixture.tree.node(at: path(relative)))
    }

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "", action: action, keyEquivalent: "")
    }

    /// ツリーから `paths` の行をドラッグしたときの中身（アウトラインのデータソースが書くもの）
    private func dragging(
        _ paths: [String], from fixture: FileNavigatorFixture, mask: NSDragOperation = [.move, .copy, .generic],
        source: Any?? = nil
    ) throws -> FakeDraggingInfo {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboards.append(pasteboard)
        pasteboard.clearContents()
        let writers = try paths.map { relative in
            try #require(fixture.controller.outlineView(fixture.outlineView, pasteboardWriterForItem: try node(relative, in: fixture)))
        }
        pasteboard.writeObjects(writers)
        return FakeDraggingInfo(pasteboard: pasteboard, source: source ?? fixture.outlineView, mask: mask)
    }

    private func validate(_ info: FakeDraggingInfo, onto relative: String?, index: Int = NSOutlineViewDropOnItemIndex,
                          in fixture: FileNavigatorFixture) throws -> NSDragOperation {
        let item = try relative.map { try node($0, in: fixture) }
        return fixture.controller.outlineView(fixture.outlineView, validateDrop: info, proposedItem: item, proposedChildIndex: index)
    }

    private func drop(_ info: FakeDraggingInfo, onto relative: String?, in fixture: FileNavigatorFixture) async throws -> Bool {
        let item = try relative.map { try node($0, in: fixture) }
        let accepted = fixture.controller.outlineView(fixture.outlineView, acceptDrop: info, item: item, childIndex: NSOutlineViewDropOnItemIndex)
        await fixture.controller.fileOperationTask?.value
        return accepted
    }

    // MARK: - ドラッグの中身と、受けるドラッグの型

    /// 行のドラッグはアプリ専用の型（相対パス）とファイル URL を載せる。ドロップを受ける型は専用の型だけ
    @Test func dragCarriesTheTreeTypeAndAFileURL() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])
        let writer = try #require(fixture.controller.outlineView(fixture.outlineView, pasteboardWriterForItem: try node("a.txt", in: fixture)))
        let item = try #require(writer as? NSPasteboardItem)

        #expect(item.string(forType: FileTreePasteboard.treeItemType) == "a.txt")
        let url = try #require(item.string(forType: .fileURL).flatMap(URL.init(string:)))
        #expect(url == fixture.controller.locator.fileURL(for: path("a.txt")))
        #expect(fixture.outlineView.registeredDraggedTypes == [FileTreePasteboard.treeItemType])
        // Finder のドラッグ（ファイル URL だけ）は、ツリーのドロップ先にならない
        #expect(!fixture.outlineView.registeredDraggedTypes.contains(.fileURL))
    }

    // MARK: - ドロップの可否（FT-02）

    /// フォルダの上、フォルダの中のファイルの上、行の間はそのフォルダへの移動。同じ場所と自分の中へは受けない
    @Test func dropIsAcceptedOnlyIntoAnotherFolder() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt", "Sources/core/c.txt", "Lib/"])
        await fixture.expandAsUser("Sources")

        let file = try dragging(["a.txt"], from: fixture)
        #expect(try validate(file, onto: "Sources", in: fixture) == .move)
        #expect(try validate(file, onto: "Sources/b.txt", in: fixture) == .move)
        #expect(try validate(file, onto: "Sources", index: 0, in: fixture) == .move)
        // 同じ場所（ルート）: 最上位の行の間、最上位のファイルの上、自分の上
        #expect(try validate(file, onto: nil, index: 0, in: fixture) == [])
        #expect(try validate(file, onto: nil, in: fixture) == [])
        #expect(try validate(file, onto: "a.txt", in: fixture) == [])

        let folder = try dragging(["Sources"], from: fixture)
        #expect(try validate(folder, onto: "Lib", in: fixture) == .move)
        #expect(try validate(folder, onto: "Sources", in: fixture) == [])
        #expect(try validate(folder, onto: "Sources/core", in: fixture) == [])
        #expect(try validate(folder, onto: "Sources/b.txt", in: fixture) == [])

        // ファイルの上は親へ、フォルダの上はそのフォルダへ
        #expect(fixture.controller.dropDirectory(forProposedItem: try node("Sources/b.txt", in: fixture)) === (try node("Sources", in: fixture)))
        #expect(fixture.controller.dropDirectory(forProposedItem: try node("a.txt", in: fixture)) === fixture.tree.root)
        #expect(fixture.controller.dropDirectory(forProposedItem: nil) === fixture.tree.root)
    }

    /// Option（操作のマスクがコピーだけ）ならコピーで、同じ場所にも落とせる。自分の中へはコピーもできない
    @Test func optionDragCopies() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt"])

        #expect(try validate(try dragging(["a.txt"], from: fixture, mask: .copy), onto: nil, in: fixture) == .copy)
        #expect(try validate(try dragging(["a.txt"], from: fixture, mask: .copy), onto: "Sources", in: fixture) == .copy)
        #expect(try validate(try dragging(["Sources"], from: fixture, mask: .copy), onto: "Sources", in: fixture) == [])
        // ⌘（一般）は移動。リンク（⌃）は受けない
        #expect(try validate(try dragging(["a.txt"], from: fixture, mask: .generic), onto: "Sources", in: fixture) == .move)
        #expect(try validate(try dragging(["a.txt"], from: fixture, mask: .link), onto: "Sources", in: fixture) == [])
    }

    /// 外からのドラッグ（出どころがない Finder など、同じアプリの別のウィンドウのツリー）は受けない（FT-08、WS-01）
    @Test func dropsFromOutsideTheTreeAreRejected() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/"])
        let other = try await makeFixture(["x.txt"])

        #expect(try validate(try dragging(["a.txt"], from: fixture, source: .some(nil)), onto: "Sources", in: fixture) == [])
        #expect(try validate(try dragging(["a.txt"], from: fixture, source: .some(other.outlineView)), onto: "Sources", in: fixture) == [])
        // 別のウィンドウのツリーの行を落としても受けない
        let foreign = try dragging(["x.txt"], from: other)
        #expect(try validate(foreign, onto: "Sources", in: fixture) == [])
        #expect(try await drop(foreign, onto: "Sources", in: fixture) == false)
        #expect(exists("x.txt", in: other))

        // ファイル URL だけのドラッグ（Finder と同じ形）
        let finder = NSPasteboard.withUniqueName()
        pasteboards.append(finder)
        finder.clearContents()
        finder.writeObjects([other.folder.appending(path: "x.txt") as NSURL])
        #expect(try validate(FakeDraggingInfo(pasteboard: finder, source: nil, mask: .copy), onto: "Sources", in: fixture) == [])
    }

    /// 名前の編集の間と、前のファイル操作の間は受けない
    @Test func dropIsRejectedWhileAnotherOperationRuns() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt", "Sources/"])
        let info = try dragging(["a.txt"], from: fixture)

        fixture.select(["b.txt"])
        fixture.controller.renameFileItem(nil)
        #expect(try validate(info, onto: "Sources", in: fixture) == [])
        try #require(fixture.controller.nameEditing).cell.nameField.currentEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(try validate(info, onto: "Sources", in: fixture) == .move)
    }

    // MARK: - 移動とコピーの実行（FT-02）

    /// 落とすと 1 つずつ移り、移動先のフォルダを展開して、届いた行を選ぶ（親と子が両方あれば親だけ）
    @Test func dropMovesItemsAndSelectsThemWhenTheyArrive() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt", "Lib/c.txt"])
        await fixture.expandAsUser("Sources")
        let info = try dragging(["a.txt", "Sources", "Sources/b.txt"], from: fixture)

        #expect(try await drop(info, onto: "Lib", in: fixture))

        #expect(!exists("a.txt", in: fixture) && !exists("Sources", in: fixture))
        #expect(contents("Lib/a.txt", in: fixture) == "x")
        #expect(contents("Lib/Sources/b.txt", in: fixture) == "x")
        #expect(fixture.tree.expandedPaths.contains(path("Lib")))
        #expect(fixture.tree.expandedPaths.contains(path("Lib/Sources")))
        #expect(fixture.prompter.failures.isEmpty)
        await fixture.settle()
        await fixture.notifyChange(["a.txt", "Sources", "Lib/a.txt", "Lib/Sources"])
        #expect(selectedPaths(fixture) == ["Lib/a.txt", "Lib/Sources"])
    }

    /// Option で落とすと、元を残してコピーする。同じ名前があれば複製の名前（上書きしない）
    @Test func optionDropCopiesWithoutOverwriting() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Lib/a.txt"])
        try Data("lib".utf8).write(to: fixture.folder.appending(path: "Lib/a.txt"))
        let word = FileOperationStrings.copyWord

        #expect(try await drop(try dragging(["a.txt"], from: fixture, mask: .copy), onto: "Lib", in: fixture))
        #expect(try await drop(try dragging(["a.txt"], from: fixture, mask: .copy), onto: nil, in: fixture))

        #expect(contents("a.txt", in: fixture) == "x")
        #expect(contents("Lib/a.txt", in: fixture) == "lib")
        #expect(contents("Lib/a \(word).txt", in: fixture) == "x")
        #expect(contents("a \(word).txt", in: fixture) == "x")
    }

    /// 移動先に同じ名前があれば上書きせずにシートで知らせ、残りをやめる（それまでに移したものは戻さない）
    @Test func moveCollisionIsReportedAndStopsTheRest() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt", "c.txt", "Lib/b.txt"])
        try Data("lib".utf8).write(to: fixture.folder.appending(path: "Lib/b.txt"))

        #expect(try await drop(try dragging(["a.txt", "b.txt", "c.txt"], from: fixture), onto: "Lib", in: fixture))

        #expect(fixture.prompter.failures == [ErrorPresenter.content(
            forFileOperation: .move, name: "b.txt", error: WorkspaceError.itemExists(path("Lib/b.txt"))
        )])
        #expect(exists("Lib/a.txt", in: fixture))
        #expect(contents("Lib/b.txt", in: fixture) == "lib")
        #expect(exists("b.txt", in: fixture) && exists("c.txt", in: fixture))
        #expect(fixture.controller.fileOperationTask == nil)
    }

    // MARK: - コピー＆ペースト（編集メニューの標準の項目）

    /// ⌘C はツリーが受け、対象のファイル URL をペーストボードに書く（親と子が両方あれば親だけ）。カットは受けない
    @Test func copyWritesFileURLs() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt"])
        await fixture.expandAsUser("Sources")
        let copy = menuItem(#selector(NSText.copy(_:)))
        #expect(!fixture.controller.validateMenuItem(copy))
        fixture.select(["a.txt", "Sources", "Sources/b.txt"])
        #expect(fixture.controller.validateMenuItem(copy))
        fixture.window.makeFirstResponder(fixture.outlineView)
        #expect(Self.responder(for: #selector(NSText.copy(_:)), in: fixture.window) === fixture.controller)
        #expect(Self.responder(for: #selector(NSText.cut(_:)), in: fixture.window) == nil)

        fixture.controller.copyFileItems(copy)

        let locator = fixture.controller.locator
        #expect(FileTreePasteboard.fileURLs(in: fixture.pasteboard) == [locator.fileURL(for: path("a.txt")), locator.fileURL(for: path("Sources"))])
        #expect(fixture.pasteboard.pasteboardItems?.allSatisfy { $0.types == [.fileURL] } == true)
    }

    /// ⌘V は、選択中のフォルダ（ファイルならその親）にコピーし、届いた行を選ぶ。同じ名前があれば複製の名前
    @Test func pasteCopiesIntoTheSelectedFolder() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt", "Lib/a.txt"])
        await fixture.expandAsUser("Sources")
        let word = FileOperationStrings.copyWord
        fixture.select(["a.txt", "Sources/b.txt"])
        fixture.controller.copyFileItems(nil)

        // 選択中のファイル（Lib の中ではない）: その親（ルート）に貼る
        fixture.select(["a.txt"])
        fixture.controller.pasteFileItems(nil)
        await fixture.controller.fileOperationTask?.value
        #expect(exists("a \(word).txt", in: fixture))
        #expect(exists("b.txt", in: fixture))

        // 閉じているフォルダ: 展開して中に貼り、届いた行を選ぶ
        fixture.select(["Lib"])
        let paste = menuItem(#selector(NSText.paste(_:)))
        #expect(fixture.controller.validateMenuItem(paste))
        fixture.controller.pasteFileItems(paste)
        #expect(fixture.tree.expandedPaths.contains(path("Lib")))
        await fixture.controller.fileOperationTask?.value
        #expect(contents("Lib/a.txt", in: fixture) == "x")
        #expect(exists("Lib/a \(word).txt", in: fixture))
        #expect(exists("Lib/b.txt", in: fixture))
        #expect(exists("Sources/b.txt", in: fixture))
        await fixture.settle()
        await fixture.notifyChange(["Lib/a \(word).txt", "Lib/b.txt"])
        #expect(selectedPaths(fixture) == ["Lib/a \(word).txt", "Lib/b.txt"])
    }

    /// ペーストを受け付けるのは、ワークスペースの中のファイル URL だけのとき。外のもの（Finder でコピーしたファイルなど）が
    /// 1 つでもあれば無効（取り込みの FT-08 は P1）。自分の中へのコピーになるときも無効
    @Test func pasteIsEnabledOnlyForItemsInTheWorkspace() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt"])
        await fixture.expandAsUser("Sources")
        let paste = menuItem(#selector(NSText.paste(_:)))
        let outside = temporaryDirectory.appending(path: "outside.txt")
        try Data("o".utf8).write(to: outside)
        let inside = fixture.controller.locator.fileURL(for: path("a.txt"))

        // 空、文字列だけ
        fixture.pasteboard.clearContents()
        #expect(!fixture.controller.validateMenuItem(paste))
        fixture.pasteboard.setString(inside.path(percentEncoded: false), forType: .string)
        #expect(!fixture.controller.validateMenuItem(paste))
        // ワークスペースの外を含む
        FileTreePasteboard.writeFileURLs([inside, outside], to: fixture.pasteboard)
        #expect(!fixture.controller.validateMenuItem(paste))
        fixture.controller.pasteFileItems(paste)
        #expect(fixture.controller.fileOperationTask == nil)
        // 中だけ（Finder がコピーした URL と同じく、ルートの実際のパスから作った URL でもよい）
        FileTreePasteboard.writeFileURLs([URL(filePath: fixture.controller.locator.rootPath + "/a.txt")], to: fixture.pasteboard)
        #expect(fixture.controller.validateMenuItem(paste))
        FileTreePasteboard.writeFileURLs([inside], to: fixture.pasteboard)
        #expect(fixture.controller.validateMenuItem(paste))
        // フォルダを自分の中へ貼ることになる
        FileTreePasteboard.writeFileURLs([fixture.controller.locator.fileURL(for: path("Sources"))], to: fixture.pasteboard)
        fixture.select(["Sources/b.txt"])
        #expect(!fixture.controller.validateMenuItem(paste))
        fixture.select(["a.txt"])
        #expect(fixture.controller.validateMenuItem(paste))
        // 名前の編集の間は、編集欄が受ける
        fixture.controller.renameFileItem(nil)
        #expect(!fixture.controller.validateMenuItem(paste))
        #expect(Self.responder(for: #selector(NSText.paste(_:)), in: fixture.window) is NSTextView)
        try #require(fixture.controller.nameEditing).cell.nameField.currentEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    }

    /// 行のない場所のコンテキストメニューの「ペースト」（T24。計画 8.3 の G57）は、選択にかかわらずルートに貼り付ける。
    /// 行のコンテキストメニューの「コピー」「ペースト」は、編集メニューと同じセレクタでこのビューコントローラに送る
    @Test func contextMenusCopyAndPasteWithTheEditMenuSelectors() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/a.txt", "Lib/"])
        await fixture.expandAsUser("Sources")
        let rowMenu = try #require(fixture.outlineView.menu)
        let rowCopy = try #require(rowMenu.items.first { $0.action == #selector(NSText.copy(_:)) })
        let rowPaste = try #require(rowMenu.items.first { $0.action == #selector(NSText.paste(_:)) })
        #expect(rowCopy.title == FileCommandTitles.copy)
        #expect(rowPaste.title == FileCommandTitles.paste)
        #expect(rowCopy.target === fixture.controller && rowPaste.target === fixture.controller)
        #expect(rowCopy.keyEquivalent.isEmpty && rowPaste.keyEquivalent.isEmpty)

        fixture.select(["Sources/a.txt"])
        #expect(fixture.controller.validateMenuItem(rowCopy))
        fixture.controller.copyFileItems(rowCopy)
        #expect(FileTreePasteboard.fileURLs(in: fixture.pasteboard) == [fixture.controller.locator.fileURL(for: path("Sources/a.txt"))])

        let backgroundMenu = try #require(fixture.outlineView.backgroundMenu)
        let backgroundPaste = try #require(backgroundMenu.items.first { $0.action == #selector(NSText.paste(_:)) })
        #expect(backgroundPaste.title == FileCommandTitles.paste)
        #expect(fixture.controller.validateMenuItem(backgroundPaste))
        fixture.controller.pasteFileItems(backgroundPaste)
        await fixture.controller.fileOperationTask?.value

        #expect(contents("a.txt", in: fixture) == "x")
        #expect(!exists("Sources/a \(FileOperationStrings.copyWord).txt", in: fixture))
    }

    /// ペーストボードのファイル URL をワークスペースのパスに直す（ディスクを読まず、要素で比べる）
    @Test func locatorMapsFileURLsLexically() {
        let locator = WorkspaceFileLocator(rootPath: "/private/tmp/Project")
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/Project/src/a.txt")) == path("src/a.txt"))
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/Project", directoryHint: .isDirectory)) == .root)
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/Project/src/../a.txt")) == path("a.txt"))
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/Project/./src/a.txt")) == path("src/a.txt"))
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/Project/../a.txt")) == nil)
        // 別名のパス（`/tmp` は `/private/tmp` へのリンク）は解決しないので、外とみなす
        #expect(locator.workspacePath(for: URL(filePath: "/tmp/Project/src/a.txt")) == nil)
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/ProjectX/a.txt")) == nil)
        #expect(locator.workspacePath(for: URL(filePath: "/private/tmp/a.txt")) == nil)
        #expect(locator.workspacePath(for: URL(string: "https://example.com/private/tmp/Project/a.txt")!) == nil)
        // 名前の正規化の形が違っても同じ項目（URL は名前を NFD にする）
        let composed = WorkspaceFileLocator(rootPath: "/private/tmp/caf\u{E9}")
        #expect(composed.workspacePath(for: URL(filePath: "/private/tmp/cafe\u{301}/r\u{E9}sum\u{E9}.txt")) == path("re\u{301}sume\u{301}.txt"))
        #expect(locator.fileURL(for: path("src/a.txt")).isFileURL)
    }

    /// レスポンダチェーンで `action` に応える最初の応答者（`NSApp.target(forAction:)` と同じ探し方。ウィンドウはキーでなくてよい）
    private static func responder(for action: Selector, in window: NSWindow) -> NSResponder? {
        var responder = window.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        return nil
    }
}

/// 移動で開いているタブが追従する（ED-04）。エディタの画面とアンドゥの履歴を確かめるので、ワークスペースのウィンドウで開く
@MainActor
final class FileTransferTabTests {
    private let temporaryDirectory: URL

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "FileTransferTabTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    /// 未保存の文書を含むフォルダを落として移すと、同じタブとエディタのまま新しいパスになり、未保存の変更とアンドゥの履歴が残る
    @Test func movingAFolderKeepsItsTabEditorUnsavedChangesAndUndo() async throws {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        for file in ["Sources/a.txt", "Lib/"] {
            try FileNavigatorFixture.create(file, in: url)
        }
        let folder = try WorkspaceFolder(resolving: url)
        let pasteboard = NSPasteboard.withUniqueName()
        let dragPasteboard = NSPasteboard.withUniqueName()
        var commands = FileCommandEnvironment(pasteboard: pasteboard) { _ in }
        let prompter = FakeFileOperationPrompter()
        commands.fileOperationPrompter = prompter
        let controller = WorkspaceWindowController(
            session: WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url)),
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(
                storage: StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory)),
                workspaceID: folder.workspaceID
            ),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            fileCommands: commands
        )
        defer {
            controller.window?.close()
            controller.session.close()
            pasteboard.releaseGlobally()
            dragPasteboard.releaseGlobally()
        }
        await controller.prepare()
        _ = controller.window?.contentView
        let session = controller.session
        let navigator = try #require(controller.splitViewController.navigatorViewController.fileNavigator)
        session.fileTree.loadRoot()
        await session.fileTree.waitForPendingLoads()
        navigator.applyModelChanges()

        let document = session.documents.open(WorkspacePath("Sources/a.txt")!, presentation: .pinned)
        await session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        let textView = try #require(controller.selectedEditorTextView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.insertText("edit ", replacementRange: textView.selectedRange())
        textView.breakUndoCoalescing()
        let undoManager = try #require(document.textDocument).undoManager
        #expect(textView.undoManager === undoManager)
        #expect(document.hasUnsavedChanges)
        #expect(undoManager.canUndo)

        dragPasteboard.clearContents()
        let sources = try #require(session.fileTree.node(at: WorkspacePath("Sources")!))
        let lib = try #require(session.fileTree.node(at: WorkspacePath("Lib")!))
        dragPasteboard.writeObjects([try #require(navigator.outlineView(navigator.outlineView, pasteboardWriterForItem: sources))])
        let info = FakeDraggingInfo(pasteboard: dragPasteboard, source: navigator.outlineView, mask: [.move, .copy, .generic])
        #expect(navigator.outlineView(navigator.outlineView, acceptDrop: info, item: lib, childIndex: NSOutlineViewDropOnItemIndex))
        await navigator.fileOperationTask?.value
        await session.documents.waitForPendingDiskChecks()
        controller.editorTabs.applyModelChanges()

        #expect(prompter.failures.isEmpty)
        #expect(document.path == WorkspacePath("Lib/Sources/a.txt")!)
        #expect(session.documents.documents.count == 1)
        #expect(document.hasUnsavedChanges)
        #expect(document.diskStatus == .present)
        #expect(try #require(controller.editorTabs.documentViewController(for: document)) === documentController)
        #expect(controller.selectedEditorTextView === textView)
        // アンドゥの履歴も残る（戻すと開いた時点に戻り、やり直すと編集が戻る）
        #expect(textView.undoManager === undoManager)
        undoManager.undo()
        #expect(textView.string == "x")
        #expect(!document.hasUnsavedChanges)
        undoManager.redo()
        #expect(textView.string == "edit x")
        #expect(document.hasUnsavedChanges)
        // 保存は新しいパスに書く
        #expect(await controller.save(document))
        let saved = try String(contentsOf: url.appending(path: "Lib/Sources/a.txt"), encoding: .utf8)
        #expect(saved == "edit x")
        await controller.stateKeeper.flush()
    }
}

/// 移動とコピーの失敗の文言（T15。設計書 9 章）
@MainActor
struct FileTransferErrorContentTests {
    @Test func moveAndCopyFailuresNameTheItem() {
        let path = WorkspacePath("Lib/a.txt")!
        let name = "a.txt"
        let move = ErrorPresenter.content(forFileOperation: .move, name: name, error: WorkspaceError.itemExists(path))
        #expect(move.message == String(localized: "“\(name)” couldn’t be moved."))
        #expect(move.informativeText == String(localized: "An item with the same name already exists in the destination folder."))
        let copy = ErrorPresenter.content(forFileOperation: .copy, name: name, error: WorkspaceError.itemNotFound(path))
        #expect(copy.message == String(localized: "“\(name)” couldn’t be copied."))
        #expect(copy.informativeText == String(localized: "The item no longer exists."))
        // コピーの衝突（決め直しの上限を超えた）は、名前の衝突の文
        let copyExists = ErrorPresenter.content(forFileOperation: .copy, name: name, error: WorkspaceError.itemExists(path))
        #expect(copyExists.informativeText != move.informativeText)
    }
}

/// 偽のドラッグの情報（出どころ、操作のマスク、ペーストボードだけを持つ）。実際のドラッグは UI テストで確かめる
@MainActor
final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSource: Any?
    let draggingSourceOperationMask: NSDragOperation

    init(pasteboard: NSPasteboard, source: Any?, mask: NSDragOperation) {
        draggingPasteboard = pasteboard
        draggingSource = source
        draggingSourceOperationMask = mask
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [],
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
