import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// メニューの全項目の action を、応答者チェーンのどこかが実装している（T24。設計書 2.1、NFR-08）。
///
/// 実装のないセレクタの項目は、どの状態でも無効のまま残る（押せない項目が紛れ込む）。一時フォルダをワークスペースのウィンドウで
/// 開き（画面には出さない）、エディタとツリーをそれぞれ最初の応答者にしてたどった応答者と、AppKit がその後にたどるもの
/// （ウィンドウの delegate、`NSApp`、`AppDelegate`）を集め、どれかが応えるかを確かめる。ウェルカムと設定のウィンドウで受ける
/// 項目も、受け手は `AppDelegate` か `NSWindow` なので、この集まりに入る
@MainActor
final class MenuResponderChainTests {
    private let temporaryDirectory: URL
    private var controller: WorkspaceWindowController?
    private let pasteboard = NSPasteboard.withUniqueName()

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "MenuResponderChainTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() async {
        if let controller {
            controller.window?.close()
            controller.session.close()
            await controller.stateKeeper.flush()
        }
        pasteboard.releaseGlobally()
    }

    /// `a.txt` を開いたワークスペースのウィンドウ
    private func openWindow() async throws -> WorkspaceWindowController {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileNavigatorFixture.create("a.txt", in: url)
        let folder = try WorkspaceFolder(resolving: url)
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
        self.controller = controller
        await controller.prepare()
        _ = controller.window?.contentView
        controller.session.fileTree.loadRoot()
        await controller.session.fileTree.waitForPendingLoads()
        let document = controller.session.documents.open(WorkspacePath("a.txt")!, presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        return controller
    }

    /// `firstResponder` から `nextResponder` でたどった応答者
    private static func chain(from firstResponder: NSResponder) -> [NSResponder] {
        Array(sequence(first: firstResponder, next: \.nextResponder))
    }

    /// エディタとツリーを最初の応答者にしたときに、AppKit がメニューの action を探してたどる相手
    private func responders(in controller: WorkspaceWindowController) throws -> [NSObject] {
        let window = try #require(controller.window)
        let textView = try #require(controller.selectedEditorTextView)
        let navigator = try #require(controller.splitViewController.navigatorViewController.fileNavigator)
        var responders: [NSObject] = []
        #expect(window.makeFirstResponder(textView))
        responders += Self.chain(from: textView)
        #expect(window.makeFirstResponder(navigator.outlineView))
        responders += Self.chain(from: navigator.outlineView)
        // 変更のナビゲータ（T40）。選ぶと中身を作る
        controller.splitViewController.navigatorViewController.showNavigator(.changes)
        let changes = try #require(controller.splitViewController.navigatorViewController.changesNavigator)
        #expect(window.makeFirstResponder(changes.outlineView))
        responders += Self.chain(from: changes.outlineView)
        // 応答者チェーンの後に、ウィンドウの delegate、アプリ、アプリの delegate をたどる（NSApplication の sendAction）
        if let delegate = window.delegate as? NSObject {
            responders.append(delegate)
        }
        responders.append(NSApp)
        responders.append(try #require(NSApp.delegate as? AppDelegate))
        return responders
    }

    private func allItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items + menu.items.compactMap(\.submenu).flatMap { allItems(in: $0) }
    }

    @Test func everyMainMenuActionIsImplementedInTheResponderChain() async throws {
        let controller = try await openWindow()
        let responders = try responders(in: controller)
        // 受け手として想定している型がたどれている
        #expect(responders.contains { $0 is CodeTextView })
        #expect(responders.contains { $0 is FileNavigatorViewController })
        #expect(responders.contains { $0 is ChangesNavigatorViewController })
        #expect(responders.contains { $0 === controller })
        #expect(responders.contains { $0 is WorkspaceSplitViewController })
        #expect(responders.contains { $0 is NSWindow })

        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        // 最近使った項目を開く のサブメニューは、開くたびに項目を作る
        RecentFoldersMenuController.populate(mainMenu.openRecentMenu, with: RecentFolderItem.items(from: [temporaryDirectory]))
        let commands = allItems(in: mainMenu.menu).filter { $0.action != nil && $0.submenu == nil }
        #expect(commands.count > 40)
        let unimplemented = commands.filter { item in
            !responders.contains { $0.responds(to: item.action) }
        }
        // NSDocumentController はこの集まりに入れない。最後の NSDocumentController に届くセレクタ（clearRecentDocuments: など）は、
        // ワークスペースのウィンドウがなくても有効になってしまうので使わない（設計書 2.2、2.3）
        #expect(unimplemented.isEmpty, "\(unimplemented.map { "\($0.title): \(String(describing: $0.action))" })")
        await tearDown()
    }

    /// 実装のないセレクタを、上の確かめ方が見つける
    @Test func detectsAnUnimplementedSelector() async throws {
        let controller = try await openWindow()
        let responders = try responders(in: controller)
        #expect(!responders.contains { $0.responds(to: Selector(("noSuchMenuCommand:"))) })
        #expect(!responders.contains { $0.responds(to: #selector(NSDocumentController.clearRecentDocuments(_:))) })
        await tearDown()
    }

    /// ツリーのコンテキストメニューは target をナビゲータにしていて、その action をナビゲータが実装している
    @Test func everyFileTreeContextMenuActionIsImplementedByTheNavigator() async throws {
        let controller = try await openWindow()
        let navigator = try #require(controller.splitViewController.navigatorViewController.fileNavigator)
        for menu in [navigator.outlineView.menu, navigator.outlineView.backgroundMenu] {
            let items = try #require(menu).items.filter { !$0.isSeparatorItem }
            #expect(!items.isEmpty)
            for item in items {
                #expect(item.target === navigator, "\(item.title)")
                #expect(navigator.responds(to: item.action), "\(item.title)")
            }
        }
        await tearDown()
    }

    /// 「変更」ナビゲータのコンテキストメニュー（T40。T53 で点検）は target を nil にして一覧から送り、その action をナビゲータが
    /// 実装している。題は「ソース管理」のメニューと同じで、キー等価は付けない
    @Test func everyChangesContextMenuActionIsImplementedByTheNavigator() async throws {
        let controller = try await openWindow()
        controller.splitViewController.navigatorViewController.showNavigator(.changes)
        let changes = try #require(controller.splitViewController.navigatorViewController.changesNavigator)
        let items = try #require(changes.outlineView.menu).items.filter { !$0.isSeparatorItem }
        #expect(items.map(\.title) == [
            SourceControlStrings.stage, SourceControlStrings.unstage, SourceControlStrings.discard, FileCommandTitles.showInFinder,
        ])
        for item in items {
            #expect(item.target == nil, "\(item.title)")
            #expect(item.keyEquivalent.isEmpty, "\(item.title)")
            #expect(changes.responds(to: item.action), "\(item.title)")
        }
        // メインメニューの「ソース管理」にも同じセレクタがある
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let mainActions = Set(allItems(in: mainMenu.menu).compactMap(\.action))
        #expect(items.allSatisfy { mainActions.contains($0.action!) })
        await tearDown()
    }
}
