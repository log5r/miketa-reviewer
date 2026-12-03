import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 開いているタブの保存と復元（WS-05、設計書 7.2）と、ウィンドウの段で受けるタブのコマンド（設計書 2.3）。
/// ウィンドウは作るが画面には出さない。
@MainActor
final class EditorTabsRestorationTests {
    private let temporaryDirectory: URL
    private let storage: StateStorage
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "EditorTabsRestorationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    private func makeFolder(_ files: [String: String]) throws -> WorkspaceFolder {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (file, text) in files {
            try EditorTabsFixture.write(Data(text.utf8), to: file, in: url)
        }
        return try WorkspaceFolder(resolving: url)
    }

    private func stateFile(for folder: WorkspaceFolder) -> StateFile<WindowState> {
        StateFile(url: storage.workspaceDirectoryURL(for: folder.workspaceID)
            .appending(path: "window-state.json", directoryHint: .notDirectory))
    }

    /// 状態を読んで当てたウィンドウ（監視はしない）
    private func openWindow(_ folder: WorkspaceFolder) async throws -> WorkspaceWindowController {
        let controller = WorkspaceWindowController(
            session: WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url)),
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            fileCommands: FileCommandEnvironment(pasteboard: .withUniqueName()) { _ in }
        )
        controllers.append(controller)
        await controller.prepare()
        await controller.session.documents.waitForPendingLoads()
        _ = controller.window?.contentView
        controller.editorTabs.applyModelChanges()
        return controller
    }

    private func close(_ controller: WorkspaceWindowController) async {
        controller.window?.close()
        controller.session.close()
        await controller.stateKeeper.flush()
    }

    // MARK: - 復元

    @Test func tabsSelectionAndViewStateAreRestoredWithoutReadingOtherTabs() async throws {
        let folder = try makeFolder(["a.txt": "a", "b.txt": "b\nb\nb", "c.txt": "c"])
        let viewState = TextViewState(selection: 2..<3, firstVisibleLine: 0)
        try await stateFile(for: folder).save(WindowState(layout: WindowLayout(), openDocuments: OpenDocumentsState(
            tabs: [
                OpenDocumentTabState(path: path("a.txt")),
                OpenDocumentTabState(path: path("gone.txt")),
                OpenDocumentTabState(path: path("b.txt"), viewState: viewState),
                OpenDocumentTabState(path: path("c.txt"), isPreview: true),
            ],
            selectedPath: path("b.txt")
        )))

        let controller = try await openWindow(folder)
        let documents = controller.session.documents

        // 存在しないファイルのタブは除き、選択中のタブだけを読む
        #expect(documents.documents.map(\.path) == [path("a.txt"), path("b.txt"), path("c.txt")])
        #expect(documents.selected?.path == path("b.txt"))
        #expect(documents.preview?.path == path("c.txt"))
        #expect(documents.documents.map { $0.textDocument != nil } == [false, true, false])
        #expect(documents.selected?.viewState == viewState)

        // 中央の領域にタブが載る
        let editorArea = controller.splitViewController.editorAreaViewController
        #expect(editorArea.contentViewController === controller.editorTabs)
        #expect(controller.editorTabs.tabBar.tabViews.map(\.item.name) == ["a.txt", "b.txt", "c.txt"])
        await close(controller)
    }

    @Test func openingSelectingAndClosingIsSavedAndRestored() async throws {
        let folder = try makeFolder(["a.txt": "a", "b.txt": "b"])
        let first = try await openWindow(folder)
        let documents = first.session.documents
        documents.open(path("a.txt"), presentation: .pinned)
        documents.open(path("b.txt"), presentation: .preview)
        let a = try #require(documents.document(at: path("a.txt")))
        documents.select(a)
        await documents.waitForPendingLoads()
        // 閉じるときの recordCurrentState() が今の一覧を写す（購読の非同期の配送を待たない。実時間に依存させない）
        await close(first)

        let saved = await stateFile(for: folder).load().value.openDocuments
        #expect(saved.tabs.map(\.path) == [path("a.txt"), path("b.txt")])
        #expect(saved.tabs.map(\.isPreview) == [false, true])
        #expect(saved.selectedPath == path("a.txt"))

        let second = try await openWindow(folder)
        #expect(second.session.documents.documents.map(\.path) == [path("a.txt"), path("b.txt")])
        #expect(second.session.documents.selected?.path == path("a.txt"))
        await close(second)
    }

    /// 開く・選ぶ・固定にする・閉じるは、閉じるのを待たずに購読が状態に写す（設計書 7.2）。
    /// 購読の配送を `waitForSubscribedState` で待ち、実時間では待たない。閉じるときの `recordCurrentState()` は通さない
    @Test(.timeLimit(.minutes(1))) func tabChangesAreRecordedByTheSubscription() async throws {
        let folder = try makeFolder(["a.txt": "a", "b.txt": "b"])
        let controller = try await openWindow(folder)
        let documents = controller.session.documents
        /// 写した状態が、タブ（プレビューは名前の後に「*」）と選択に一致する
        func recorded(_ tabs: [String], selected: String) -> (WindowState) -> Bool {
            { state in
                state.openDocuments.tabs.map { $0.path.description + ($0.isPreview ? "*" : "") } == tabs
                    && state.openDocuments.selectedPath == WorkspacePath(selected)
            }
        }

        let a = documents.open(path("a.txt"), presentation: .pinned)
        await controller.waitForSubscribedState(where: recorded(["a.txt"], selected: "a.txt"))
        let b = documents.open(path("b.txt"), presentation: .preview)
        await controller.waitForSubscribedState(where: recorded(["a.txt", "b.txt*"], selected: "b.txt"))
        documents.select(a)
        await controller.waitForSubscribedState(where: recorded(["a.txt", "b.txt*"], selected: "a.txt"))
        documents.pin(b)
        await controller.waitForSubscribedState(where: recorded(["a.txt", "b.txt"], selected: "a.txt"))
        documents.close(b)
        await controller.waitForSubscribedState(where: recorded(["a.txt"], selected: "a.txt"))

        // 保存するのは購読が写した状態（閉じる前にまとめて書かせる）
        await controller.stateKeeper.flush()
        let saved = await stateFile(for: folder).load().value.openDocuments
        #expect(saved.tabs.map(\.path) == [path("a.txt")])
        #expect(saved.selectedPath == path("a.txt"))
        await documents.waitForPendingLoads()
        await close(controller)
    }

    /// 復元する前の空の一覧で、保存済みのタブを上書きしない。タブがなければ空の表示
    @Test func windowWithoutTabsShowsTheEmptyState() async throws {
        let folder = try makeFolder(["a.txt": "a"])
        let controller = try await openWindow(folder)
        let editorArea = controller.splitViewController.editorAreaViewController
        #expect(editorArea.contentViewController == nil)
        #expect(!editorArea.emptyStateLabel.isHidden)

        let document = controller.session.documents.open(path("a.txt"), presentation: .pinned)
        controller.editorTabs.applyModelChanges()
        #expect(editorArea.contentViewController === controller.editorTabs)

        controller.session.documents.close(document)
        controller.editorTabs.applyModelChanges()
        #expect(editorArea.contentViewController == nil)
        await close(controller)
    }

    // MARK: - タブのコマンド

    @Test func nextAndPreviousTabCommandsNeedTwoTabs() async throws {
        let folder = try makeFolder(["a.txt": "a", "b.txt": "b"])
        let controller = try await openWindow(folder)
        let documents = controller.session.documents
        let next = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.selectNextEditorTab(_:)), keyEquivalent: "")
        let previous = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.selectPreviousEditorTab(_:)), keyEquivalent: "")

        let a = documents.open(path("a.txt"), presentation: .pinned)
        #expect(!controller.validateMenuItem(next))
        #expect(!controller.validateMenuItem(previous))

        let b = documents.open(path("b.txt"), presentation: .pinned)
        #expect(controller.validateMenuItem(next))
        #expect(controller.validateMenuItem(previous))
        controller.selectNextEditorTab(nil)
        #expect(documents.selected === a)
        controller.selectPreviousEditorTab(nil)
        #expect(documents.selected === b)
        await close(controller)
    }

    /// 閉じるときに、購読がまだ届けていないカーソルの位置も保存する
    @Test func closingTheWindowSavesTheCurrentCursor() async throws {
        let folder = try makeFolder(["a.txt": "hello\nworld"])
        let controller = try await openWindow(folder)
        let document = controller.session.documents.open(path("a.txt"), presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        documentController.view.layoutSubtreeIfNeeded()
        documentController.editor?.textView.setSelectedRange(NSRange(location: 8, length: 0))

        await close(controller)

        let saved = await stateFile(for: folder).load().value.openDocuments
        #expect(saved.tabs.first?.viewState?.selection == 8..<8)
    }
}
