import AppKit
import Foundation
import GitKit
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ワークスペースのウィンドウの構成（仕様 3.1、NFR-08）。ウィンドウは作るが画面には出さない。
@MainActor
final class WorkspaceWindowLayoutTests {
    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "WorkspaceWindowLayoutTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    /// 画面に出さないワークスペースのウィンドウ。状態は読まない（既定のレイアウト）。
    private func makeWindowController() throws -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: temporaryDirectory)
        // セッションは始めない（監視も一覧もしない）。ウィンドウの構成だけを確かめる
        let session = WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url))
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        let controller = WorkspaceWindowController(
            session: session, folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings()
        )
        controllers.append(controller)
        return controller
    }

    private func closeAll() {
        for controller in controllers {
            controller.window?.close()
        }
    }

    /// 表示メニューの項目（`MainMenuBuilder` が作るもの）。
    private func viewMenuItem(action: Selector) throws -> NSMenuItem {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let viewMenu = try #require(mainMenu.menu.items[3].submenu)
        return try #require(viewMenu.items.first { $0.action == action })
    }

    /// `action` を target を nil にして送ったときに、`window` の中で受ける応答者。
    ///
    /// `NSApplication.target(forAction:to:from:)` と同じ順に、最初の応答者からたどる（各応答者が応じなければ
    /// `supplementalTarget(forAction:sender:)` を見る）。画面に出していないウィンドウはキーウィンドウにならないので、
    /// `NSApplication` には探させずにここでたどる。
    private func target(for action: Selector, in window: NSWindow) -> AnyObject? {
        var responder: NSResponder? = window.firstResponder
        while let current = responder {
            if current.responds(to: action) {
                return current
            }
            if let target = current.supplementalTarget(forAction: action, sender: nil) {
                return target as AnyObject
            }
            responder = current.nextResponder
        }
        return nil
    }

    /// メニューの項目の有効・無効を、AppKit が決めるときと同じ受け手と方法で求める。受け手がなければ無効。
    private func validate(_ item: NSMenuItem, in window: NSWindow) throws -> Bool {
        guard let target = target(for: try #require(item.action), in: window) else { return false }
        if let validation = target as? NSMenuItemValidation {
            return validation.validateMenuItem(item)
        }
        if let validation = target as? NSUserInterfaceValidations {
            return validation.validateUserInterfaceItem(item)
        }
        return true
    }

    /// メニューの項目を選んだときと同じように、アクションを受け手に送る。
    private func perform(_ item: NSMenuItem, in window: NSWindow) throws -> Bool {
        let action = try #require(item.action)
        guard let target = target(for: action, in: window) else { return false }
        return NSApplication.shared.sendAction(action, to: target, from: item)
    }

    /// AppKit が表示メニューの項目に付ける名前。
    private static func appKitMenuTitle(_ key: String) -> String {
        Bundle(for: NSSplitViewController.self).localizedString(forKey: key, value: nil, table: "MenuCommands")
    }

    // MARK: - 領域

    @Test func windowIsSplitIntoNavigatorAndEditorArea() throws {
        defer { closeAll() }
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        let split = controller.splitViewController

        #expect(window.contentViewController === split)
        #expect(split.splitViewItems == [split.navigatorItem, split.editorAreaItem, try #require(split.inspectorItem)])
        #expect(split.navigatorItem.behavior == .sidebar)
        #expect(split.navigatorItem.viewController === split.navigatorViewController)
        #expect(split.editorAreaItem.viewController === split.editorAreaViewController)
        #expect(!split.navigatorItem.isCollapsed)
        // サイドバーとインスペクタをタイトルバーの下まで広げる
        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.contentRect(forFrameRect: window.frame).size == WorkspaceWindowController.defaultContentSize)
    }

    @Test func defaultNavigatorFitsFileAndChangeLabels() async throws {
        defer { closeAll() }
        let path = try #require(WorkspacePath("README.md"))
        try Data("hello".utf8).write(to: temporaryDirectory.appending(path: path.description))
        let controller = try makeWindowController()
        await controller.prepare()
        let tree = controller.session.fileTree
        tree.loadRoot()
        await tree.waitForPendingLoads()
        let files = try #require(controller.splitViewController.navigatorViewController.fileNavigator)
        files.applyModelChanges()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let node = try #require(tree.node(at: path))
        let row = files.outlineView.row(forItem: node)
        let cell = try #require(files.outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileTreeCellView)
        cell.layoutSubtreeIfNeeded()
        let name = try #require(cell.textField)
        #expect(name.frame.width >= name.intrinsicContentSize.width - 1)

        let navigator = controller.splitViewController.navigatorViewController
        navigator.showNavigator(.changes)
        let changes = try #require(navigator.changesNavigator)
        let mapping = try #require(RepositoryPathMapping(workspaceRoot: temporaryDirectory, workTree: temporaryDirectory))
        let status = RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil),
                                      entries: [.untracked(RepoPath("Notes/README.md")), .untracked(RepoPath("Sources/Greeting.swift"))])
        changes.apply(.list(ChangeList(status: status, mapping: mapping), refreshFailed: false))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let outline = changes.outlineView
        for (row, parent) in [(1, "Notes"), (2, "Sources")] {
            let cell = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ChangeCellView)
            cell.layoutSubtreeIfNeeded()
            let name = try #require(cell.textField)
            let labels = cell.subviews.compactMap { $0 as? NSTextField }
            let folder = try #require(labels.first { $0.stringValue == parent })
            let status = try #require(labels.first { $0.stringValue == ChangesPresentation.letter(of: .untracked) })
            #expect(name.frame.width >= name.intrinsicContentSize.width - 1)
            #expect(status.frame.width >= status.intrinsicContentSize.width - 1)
            #expect(!folder.isHidden)
        }
    }

    /// インスペクタはエージェントの対話パネル（T64）。標準のインスペクタの分割項目で、ツールバーに切り替えを置く
    @Test func windowHasAgentInspector() throws {
        defer { closeAll() }
        let controller = try makeWindowController()
        let split = controller.splitViewController
        let inspector = try #require(split.inspectorItem)

        #expect(inspector.behavior == .inspector)
        #expect(inspector.viewController === controller.agentPanel)
        #expect(split.inspectorViewController === controller.agentPanel)
        #expect(controller.window?.toolbar?.items.contains { $0.itemIdentifier == .toggleInspector } == true)
        #expect(controller.window?.toolbar?.items.contains { $0.itemIdentifier == .inspectorTrackingSeparator } == true)
    }

    /// 表示 > インスペクタを表示（⌥⌘I。T64）は、ウィンドウの分割が受けて開閉する
    @Test func viewMenuTogglesInspector() throws {
        defer { closeAll() }
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        let item = try viewMenuItem(action: #selector(NSSplitViewController.toggleInspector(_:)))
        let inspector = try #require(controller.splitViewController.inspectorItem)

        #expect(item.keyEquivalent == "i")
        #expect(item.keyEquivalentModifierMask == [.command, .option])
        #expect(try validate(item, in: window))
        #expect(!inspector.isCollapsed)
        #expect(try perform(item, in: window))
        #expect(inspector.isCollapsed)
        #expect(try validate(item, in: window))
        #expect(item.title == Self.appKitMenuTitle("Show Inspector"))
    }

    /// ウィンドウを狭めると、中央の領域の最小の幅を保つためにサイドバーが自動で折りたたまれる。
    @Test func sidebarCollapsesWhenWindowNarrows() throws {
        defer { closeAll() }
        let split = try makeWindowController().splitViewController

        #expect(split.navigatorItem.canCollapse)
        #expect(split.navigatorItem.canCollapseFromWindowResize)
        #expect(split.editorAreaItem.minimumThickness == WorkspaceSplitViewController.editorAreaMinimumThickness)
    }

    @Test func areasHaveAccessibilityIdentifiersAndLabels() throws {
        defer { closeAll() }
        let split = try makeWindowController().splitViewController
        let navigatorView = split.navigatorViewController.view
        let editorAreaView = split.editorAreaViewController.view

        #expect(navigatorView.accessibilityIdentifier() == NavigatorViewController.accessibilityIdentifier)
        #expect(navigatorView.accessibilityRole() == .group)
        #expect(navigatorView.accessibilityLabel() == String(localized: "Navigator"))
        #expect(editorAreaView.accessibilityIdentifier() == EditorAreaViewController.accessibilityIdentifier)
        #expect(editorAreaView.accessibilityRole() == .group)
        #expect(editorAreaView.accessibilityLabel() == String(localized: "Editor"))
        #expect(split.splitView.accessibilityIdentifier() == WorkspaceSplitViewController.splitViewAccessibilityIdentifier)
    }

    // MARK: - ツールバー

    @Test func toolbarHasSidebarToggleAndTrackingSeparator() throws {
        defer { closeAll() }
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        let toolbar = try #require(window.toolbar)

        #expect(toolbar === controller.toolbar.toolbar)
        #expect(toolbar.delegate === controller.toolbar)
        #expect(window.toolbarStyle == .unified)
        // 差分の表示と状態の表示（Git の項目、制限モード）は並びに入っている。見せるかどうかは状態で決まる
        #expect(toolbar.items.map(\.itemIdentifier) == controller.toolbar.itemIdentifiers)

        // サイドバーの切り替えは、表示メニューの項目と同じセレクタをレスポンダチェーンへ送る
        let toggle = try #require(toolbar.items.first { $0.itemIdentifier == .toggleSidebar })
        let menuItem = try viewMenuItem(action: #selector(NSSplitViewController.toggleSidebar(_:)))
        #expect(toggle.action == menuItem.action)
        #expect(toggle.target == nil)
        #expect(toggle.view?.accessibilityIdentifier() == WorkspaceToolbar.toggleSidebarAccessibilityIdentifier)

        // 区切りはサイドバーの区切り線に揃う
        let separator = try #require(toolbar.items.first { $0.itemIdentifier == .sidebarTrackingSeparator } as? NSTrackingSeparatorToolbarItem)
        #expect(separator.splitView === controller.splitViewController.splitView)
        #expect(separator.dividerIndex == 0)
    }

    @Test func toolbarPlacesInspectorItemsAtTheTrailingEdge() {
        let toolbar = WorkspaceToolbar(hasInspector: true)

        #expect(toolbar.itemIdentifiers == [
            .toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, WorkspaceToolbar.diffLayoutItemIdentifier,
        ] + WorkspaceToolbar.sourceControlItemIdentifiers + [
            WorkspaceToolbar.agentStatusItemIdentifier, WorkspaceToolbar.restrictedModeItemIdentifier,
            .inspectorTrackingSeparator, .toggleInspector,
        ])
        #expect(WorkspaceToolbar(hasInspector: false).itemIdentifiers == [
            .toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, WorkspaceToolbar.diffLayoutItemIdentifier,
        ] + WorkspaceToolbar.sourceControlItemIdentifiers + [
            WorkspaceToolbar.agentStatusItemIdentifier, WorkspaceToolbar.restrictedModeItemIdentifier,
        ])
    }

    // MARK: - 表示メニュー

    @Test func viewMenuHasSidebarCommand() throws {
        let item = try viewMenuItem(action: #selector(NSSplitViewController.toggleSidebar(_:)))

        #expect(item.target == nil)
        #expect(item.keyEquivalent == "s")
        #expect(item.keyEquivalentModifierMask == [.command, .control])
        #expect(item.title == String(localized: "Show Sidebar"))
    }

    /// 表示メニューの項目は、サイドバーを開閉するたびに名前（表示／非表示）が変わる。
    @Test func sidebarCommandTogglesSidebarAndRetitlesMenuItem() throws {
        defer { closeAll() }
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        let split = controller.splitViewController
        let item = try viewMenuItem(action: #selector(NSSplitViewController.toggleSidebar(_:)))

        #expect(try validate(item, in: window))
        #expect(item.title == Self.appKitMenuTitle("Hide Sidebar"))

        // 何も選ばれていないウィンドウでも、ウィンドウからコマンドが分割に届く
        #expect(window.firstResponder === window)
        #expect(try perform(item, in: window))
        #expect(split.navigatorItem.isCollapsed)
        #expect(try validate(item, in: window))
        #expect(item.title == Self.appKitMenuTitle("Show Sidebar"))

        #expect(try perform(item, in: window))
        #expect(!split.navigatorItem.isCollapsed)
        #expect(try validate(item, in: window))
        #expect(item.title == Self.appKitMenuTitle("Hide Sidebar"))
    }

    /// インスペクタを持つ構成（フェーズ 3 で使う）でも、同じ仕組みで開閉と名前の切り替えができる。
    @Test func inspectorCommandWorksWhenInspectorExists() throws {
        let inspector = NSViewController()
        inspector.view = NSView()
        let split = WorkspaceSplitViewController(
            navigator: NavigatorViewController(navigators: [TestNavigators.files]),
            editorArea: EditorAreaViewController(),
            inspector: inspector
        )
        let window = NSWindow(contentViewController: split)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let item = NSMenuItem(title: "", action: #selector(NSSplitViewController.toggleInspector(_:)), keyEquivalent: "")
        let inspectorItem = try #require(split.inspectorItem)

        #expect(split.splitViewItems.last === inspectorItem)
        #expect(inspectorItem.behavior == .inspector)
        #expect(try validate(item, in: window))
        #expect(item.title == Self.appKitMenuTitle("Hide Inspector"))

        #expect(try perform(item, in: window))
        #expect(inspectorItem.isCollapsed)
        #expect(try validate(item, in: window))
        #expect(item.title == Self.appKitMenuTitle("Show Inspector"))
    }

    /// インスペクタのない構成では、インスペクタの切り替えは無効になる。
    @Test func inspectorCommandIsDisabledWithoutInspector() throws {
        let split = WorkspaceSplitViewController(
            navigator: NavigatorViewController(navigators: [TestNavigators.files]),
            editorArea: EditorAreaViewController()
        )
        let window = NSWindow(contentViewController: split)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let item = NSMenuItem(title: "", action: #selector(NSSplitViewController.toggleInspector(_:)), keyEquivalent: "")

        #expect(try validate(item, in: window) == false)
    }

    // MARK: - ナビゲータ

    /// ファイルと変更（T40）のナビゲータを並べ、最初はファイルを出す。2 つあるので切り替えを出す
    @Test func navigatorShowsFilesAndChanges() throws {
        defer { closeAll() }
        let navigator = try makeWindowController().splitViewController.navigatorViewController
        _ = navigator.view

        #expect(navigator.navigators.map(\.id) == [.files, .changes])
        #expect(navigator.selectedNavigatorID == .files)
        #expect(navigator.switcher?.segmentCount == 2)
        #expect(navigator.selectedContentViewController is FileNavigatorViewController)
        #expect(navigator.selectedContentViewController?.view.isDescendant(of: navigator.view) == true)
    }

    /// ウィンドウを開いたときのフォーカスはツリーに置く（G24）。切り替えは左上にあるので、指定しないと AppKit が
    /// 切り替えにフォーカスを置く（UI テストで見つけた）。画面に出さないので、出す前に呼ばれる `viewWillAppear` を直接呼ぶ
    @Test func windowOpensWithFocusInSelectedNavigator() throws {
        defer { closeAll() }
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        let navigator = controller.splitViewController.navigatorViewController
        _ = navigator.view
        let tree = try #require(navigator.fileNavigator?.outlineView)

        #expect(navigator.preferredFirstResponder === tree)
        navigator.viewWillAppear()
        #expect(window.initialFirstResponder === tree)
    }

    @Test func switcherAppearsWithTwoOrMoreNavigators() throws {
        let navigator = NavigatorViewController(navigators: [TestNavigators.files, TestNavigators.changes])
        _ = navigator.view

        let switcher = try #require(navigator.switcher)
        #expect(switcher.segmentCount == 2)
        #expect(switcher.selectedSegment == 0)
        #expect(switcher.trackingMode == .selectOne)
        #expect(switcher.toolTip(forSegment: 1) == TestNavigators.changes.title)
        #expect(switcher.image(forSegment: 1)?.accessibilityDescription == TestNavigators.changes.title)
        #expect(switcher.accessibilityIdentifier() == NavigatorViewController.switcherAccessibilityIdentifier)
        #expect(switcher.accessibilityLabel() == String(localized: "Navigator"))
        #expect(switcher.isDescendant(of: navigator.view))
    }

    @Test func switcherReplacesContentAndKeepsCreatedContent() throws {
        let navigator = NavigatorViewController(navigators: [TestNavigators.files, TestNavigators.changes])
        _ = navigator.view
        let switcher = try #require(navigator.switcher)
        let filesContent = try #require(navigator.selectedContentViewController)

        switcher.selectedSegment = 1
        #expect(switcher.sendAction(switcher.action, to: switcher.target))

        #expect(navigator.selectedNavigatorID == TestNavigators.changes.id)
        let changesContent = try #require(navigator.selectedContentViewController)
        #expect(changesContent !== filesContent)
        #expect(changesContent.view.isDescendant(of: navigator.view))
        #expect(!filesContent.view.isDescendant(of: navigator.view))

        // 戻すと、前に作った中身をそのまま使う
        navigator.selectedNavigatorID = .files
        #expect(navigator.selectedContentViewController === filesContent)
        #expect(filesContent.view.isDescendant(of: navigator.view))
        #expect(!changesContent.view.isDescendant(of: navigator.view))
        #expect(switcher.selectedSegment == 0)
        #expect(navigator.children.count == 2)
    }

    @Test func selectingUnavailableNavigatorIsIgnored() {
        let navigator = NavigatorViewController(navigators: [TestNavigators.files])
        _ = navigator.view

        navigator.selectedNavigatorID = NavigatorID(rawValue: "search")

        #expect(navigator.selectedNavigatorID == .files)
    }

    @Test func navigatorSelectedBeforeLoadingIsShownWhenLoaded() throws {
        let navigator = NavigatorViewController(navigators: [TestNavigators.files, TestNavigators.changes])
        navigator.selectedNavigatorID = TestNavigators.changes.id
        #expect(navigator.selectedContentViewController == nil)

        _ = navigator.view

        #expect(navigator.switcher?.selectedSegment == 1)
        let content = try #require(navigator.selectedContentViewController)
        #expect(content.view.isDescendant(of: navigator.view))
        #expect(navigator.children.count == 1)
    }

    // MARK: - 中央の領域

    @Test func editorAreaShowsEmptyStateWithoutContent() throws {
        defer { closeAll() }
        let editorArea = try makeWindowController().splitViewController.editorAreaViewController
        _ = editorArea.view

        #expect(editorArea.contentViewController == nil)
        #expect(!editorArea.emptyStateLabel.isHidden)
        #expect(editorArea.emptyStateLabel.stringValue == String(localized: "No File Open"))
        #expect(editorArea.emptyStateLabel.accessibilityIdentifier() == EditorAreaViewController.emptyStateAccessibilityIdentifier)
    }

    @Test func editorAreaEmbedsContentAndRestoresEmptyState() {
        let editorArea = EditorAreaViewController()
        _ = editorArea.view
        let content = NSViewController()
        content.view = NSView()

        editorArea.contentViewController = content
        #expect(editorArea.emptyStateLabel.isHidden)
        #expect(content.view.superview === editorArea.view)
        #expect(content.parent === editorArea)

        editorArea.contentViewController = nil
        #expect(!editorArea.emptyStateLabel.isHidden)
        #expect(content.view.superview == nil)
        #expect(content.parent == nil)
    }

    @Test func editorAreaShowsContentSetBeforeLoading() {
        let editorArea = EditorAreaViewController()
        let content = NSViewController()
        content.view = NSView()
        editorArea.contentViewController = content

        _ = editorArea.view

        #expect(editorArea.emptyStateLabel.isHidden)
        #expect(content.view.superview === editorArea.view)
    }
}

/// テスト用のナビゲータの種類。
@MainActor
private enum TestNavigators {
    static let files = NavigatorDescriptor(id: .files, title: "Files", symbolName: "folder") { makeContent() }
    static let changes = NavigatorDescriptor(
        id: NavigatorID(rawValue: "changes"), title: "Changes", symbolName: "plusminus"
    ) { makeContent() }

    private static func makeContent() -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView()
        return controller
    }
}
