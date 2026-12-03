import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ウィンドウの段で受ける新規ファイル・新規フォルダ（T14。仕様 FT-02、設計書 2.5。計画 8.3 の G49）。
///
/// 一時フォルダをワークスペースのウィンドウで開き、画面には出さない。セッションは始めない（監視しない）ので、
/// 作った項目は監視から届いたときと同じく `FileTree.apply(_:)` で渡す
@MainActor
final class WindowFileCommandsTests {
    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []
    private var pasteboards: [NSPasteboard] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "WindowFileCommandsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() async {
        for controller in controllers {
            controller.window?.close()
            controller.session.close()
            await controller.stateKeeper.flush()
        }
        pasteboards.forEach { $0.releaseGlobally() }
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// `files`（末尾が `/` ならフォルダ）を置いたフォルダをウィンドウで開き、ツリーのルートを読んで表示する
    private func openWindow(_ files: [String]) async throws -> WorkspaceWindowController {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for file in files {
            try FileNavigatorFixture.create(file, in: url)
        }
        let folder = try WorkspaceFolder(resolving: url)
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboards.append(pasteboard)
        var commands = FileCommandEnvironment(pasteboard: pasteboard) { _ in }
        commands.fileOperationPrompter = FakeFileOperationPrompter()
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
        controllers.append(controller)
        await controller.prepare()
        _ = controller.window?.contentView
        controller.session.fileTree.loadRoot()
        try await settle(controller)
        return controller
    }

    private func navigator(of controller: WorkspaceWindowController) throws -> FileNavigatorViewController {
        try #require(controller.splitViewController.navigatorViewController.fileNavigator)
    }

    /// 読み込みが落ち着くのを待ち、差をツリーに反映する
    private func settle(_ controller: WorkspaceWindowController) async throws {
        await controller.session.fileTree.waitForPendingLoads()
        try navigator(of: controller).applyModelChanges()
    }

    private func select(_ paths: [String], in controller: WorkspaceWindowController) throws {
        let navigator = try navigator(of: controller)
        let rows = paths.compactMap { controller.session.fileTree.node(at: path($0)) }.map(navigator.outlineView.row(forItem:))
        navigator.outlineView.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
    }

    /// タブを開いて読み終え、エディタを最初の応答者にする
    private func focusEditor(on file: String, in controller: WorkspaceWindowController) async throws -> CodeTextView {
        let document = controller.session.documents.open(path(file), presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        let textView = try #require(controller.selectedEditorTextView)
        #expect(controller.window?.makeFirstResponder(textView) == true)
        return textView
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

    private func exists(_ relative: String, in controller: WorkspaceWindowController) -> Bool {
        FileManager.default.fileExists(atPath: controller.session.rootURL.appending(path: relative).path(percentEncoded: false))
    }

    /// フォーカスがエディタにあっても、⌘N はウィンドウの段が受けてツリーの選択の場所に作る。
    /// サイドバーが隠れていれば出し、届いた行で名前の編集を始める（フォーカスはツリーの編集欄へ移る）
    @Test func newFileFromTheEditorIsCreatedInTheSelectedFolder() async throws {
        let controller = try await openWindow(["Sources/a.txt", "b.txt"])
        let window = try #require(controller.window)
        let navigator = try navigator(of: controller)
        try select(["Sources"], in: controller)
        _ = try await focusEditor(on: "b.txt", in: controller)
        let sidebar = controller.splitViewController.navigatorItem
        sidebar.isCollapsed = true

        // ツリーは応答者チェーンにないので、ウィンドウのコントローラが受ける
        #expect(Self.responder(for: #selector(FileNavigatorViewController.createFile(_:)), in: window) === controller)
        #expect(Self.responder(for: #selector(FileNavigatorViewController.createFolder(_:)), in: window) === controller)
        #expect(controller.canCreateFileItem(keyWindow: window))

        controller.createFile(nil)
        #expect(!sidebar.isCollapsed)
        // 作っている間は、ほかのファイル操作を始めない
        #expect(!controller.canCreateFileItem(keyWindow: window))
        await navigator.fileOperationTask?.value

        let untitled = "Sources/" + FileOperationStrings.untitledFile
        #expect(exists(untitled, in: controller))
        #expect(controller.session.fileTree.expandedPaths.contains(path("Sources")))
        try await settle(controller)
        controller.session.fileTree.apply(WorkspaceChangeSet([FileSystemEvent(path: path(untitled), scope: .item)]))
        try await settle(controller)

        let editing = try #require(navigator.nameEditing)
        #expect(editing.node.path == path(untitled))
        #expect(editing.cell.hasFieldEditor)
        #expect(navigator.selectedNodes.map(\.path) == [path(untitled)])
        // 名前の編集の間は無効
        #expect(!controller.canCreateFileItem(keyWindow: window))
        editing.cell.nameField.currentEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(controller.canCreateFileItem(keyWindow: window))
        await tearDown()
    }

    /// 選択がなければルートに作る（新規フォルダ）
    @Test func newFolderFromTheEditorWithoutSelectionIsCreatedAtTheRoot() async throws {
        let controller = try await openWindow(["Sources/a.txt", "b.txt"])
        let navigator = try navigator(of: controller)
        _ = try await focusEditor(on: "b.txt", in: controller)

        controller.createFolder(nil)
        await navigator.fileOperationTask?.value

        var isDirectory: ObjCBool = false
        let created = controller.session.rootURL.appending(path: FileOperationStrings.untitledFolder).path(percentEncoded: false)
        #expect(FileManager.default.fileExists(atPath: created, isDirectory: &isDirectory) && isDirectory.boolValue)
        await tearDown()
    }

    /// キーウィンドウがこのウィンドウでなければ（パネル、ウェルカム、設定）無効。ツリーにフォーカスがあればツリーが受ける。
    /// 名前変更、複製、ゴミ箱はウィンドウの段では受けない
    @Test func windowLevelCommandsNeedTheKeyWindowAndLeaveRowCommandsToTheTree() async throws {
        let controller = try await openWindow(["a.txt"])
        let window = try #require(controller.window)
        let navigator = try navigator(of: controller)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }

        #expect(controller.canCreateFileItem(keyWindow: window))
        #expect(!controller.canCreateFileItem(keyWindow: panel))
        #expect(!controller.canCreateFileItem(keyWindow: nil))
        // メニューの検証はアプリのキーウィンドウを見る（テストのウィンドウはキーにならない）
        let item = NSMenuItem(title: "", action: #selector(FileNavigatorViewController.createFile(_:)), keyEquivalent: "")
        #expect(controller.validateMenuItem(item) == controller.canCreateFileItem(keyWindow: NSApp.keyWindow))

        #expect(window.makeFirstResponder(navigator.outlineView))
        #expect(Self.responder(for: #selector(FileNavigatorViewController.createFile(_:)), in: window) === navigator)
        for action in [
            #selector(FileNavigatorViewController.renameFileItem(_:)),
            #selector(FileNavigatorViewController.duplicateFileItems(_:)),
            #selector(FileNavigatorViewController.moveFileItemsToTrash(_:)),
        ] {
            #expect(!controller.responds(to: action), "\(action)")
        }
        await tearDown()
    }
}
