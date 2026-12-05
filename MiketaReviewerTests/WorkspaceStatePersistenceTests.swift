import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ウィンドウの状態の保存と復元（WS-05、NFR-08。設計書 2.2）。ウィンドウは作るが画面には出さない。
@MainActor
final class WorkspaceStatePersistenceTests {
    private let temporaryDirectory: URL
    private let storage: StateStorage
    /// `presentWindow` に渡されたウィンドウと、そのときのサイドバー
    private var presented: [(controller: WorkspaceWindowController, sidebar: PaneLayout)] = []
    // 信頼確認は WorkspaceTrustTests で確かめる
    private lazy var manager = WorkspaceWindowManager(stateStorage: storage, trustPolicy: .assumeTrusted, settings: EditorTestSupport.makeSettings()) { [unowned self] controller in
        var layout = WindowLayout()
        controller.splitViewController.captureLayout(into: &layout)
        presented.append((controller, layout.sidebar ?? PaneLayout(isCollapsed: false)))
    }
    private var looseControllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "WorkspaceStatePersistenceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// ウィンドウを閉じ、始まった状態の保存が終わるまで待つ
    private func closeAll() async {
        for controller in manager.windowControllers + looseControllers {
            controller.window?.close()
        }
        await manager.saveAllWorkspaceStates()
        for controller in looseControllers {
            await controller.stateKeeper.flush()
        }
    }

    /// 管理の外で作る、画面に出さないウィンドウ（状態は読まない）
    private func makeWindowController(folder name: String = "Project") throws -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: makeFolder(name))
        let controller = WorkspaceWindowController(
            // セッションは始めない（監視も一覧もしない）
            session: WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url)),
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings()
        )
        looseControllers.append(controller)
        return controller
    }

    /// `folder` の状態を、ウィンドウを開く前に書いておく
    private func saveState(_ layout: WindowLayout, for folder: URL) async throws {
        let keeper = WorkspaceStateKeeper(storage: storage, workspaceID: try WorkspaceID(folder: folder))
        await keeper.load()
        keeper.update { $0.layout = layout }
        await keeper.flush()
    }

    /// `folder` の保存された状態
    private func savedState(for folder: URL) async throws -> StateFileLoadResult<WindowState> {
        let directory = storage.workspaceDirectoryURL(for: try WorkspaceID(folder: folder))
        return await StateFile<WindowState>(url: directory.appending(path: "window-state.json")).load()
    }

    private func navigatorWidth(_ controller: WorkspaceWindowController) -> CGFloat {
        controller.splitViewController.navigatorViewController.view.frame.width
    }

    // MARK: - レイアウトを写す・当てる

    @Test func applyingLayoutSetsSidebarWidth() throws {
        let controller = try makeWindowController()
        let split = controller.splitViewController

        split.apply(WindowLayout(sidebar: PaneLayout(isCollapsed: false, width: 300)))

        #expect(abs(navigatorWidth(controller) - 300) < 1)
        var captured = WindowLayout()
        split.captureLayout(into: &captured)
        #expect(captured.selectedNavigator == NavigatorID.files.rawValue)
        #expect(captured.sidebar?.isCollapsed == false)
        #expect(abs((captured.sidebar?.width ?? 0) - 300) < 1)
        // インスペクタ（エージェントの対話パネル。T64）は既定で開いている
        #expect(captured.inspector?.isCollapsed == false)
    }

    /// ウィンドウのインスペクタ（T64）の幅と開閉を写して当てる（WS-05）
    @Test func agentInspectorLayoutRoundTrips() throws {
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 1200, height: 700))
        let split = controller.splitViewController
        let inspector = try #require(split.inspectorItem)

        split.apply(WindowLayout(inspector: PaneLayout(isCollapsed: false, width: 340)))
        var captured = WindowLayout()
        split.captureLayout(into: &captured)
        #expect(captured.inspector?.isCollapsed == false)
        #expect(abs((captured.inspector?.width ?? 0) - 340) < 1)

        split.apply(WindowLayout(inspector: PaneLayout(isCollapsed: true, width: 340)))
        split.captureLayout(into: &captured)
        #expect(inspector.isCollapsed)
        #expect(captured.inspector == PaneLayout(isCollapsed: true, width: 340))
    }

    /// 畳んだサイドバーは畳む前の幅を保ち、開くとその幅に戻る。
    @Test func collapsedSidebarKeepsWidthForExpansion() throws {
        let controller = try makeWindowController()
        let split = controller.splitViewController

        split.apply(WindowLayout(sidebar: PaneLayout(isCollapsed: true, width: 280)))

        #expect(split.navigatorItem.isCollapsed)
        var captured = WindowLayout(sidebar: PaneLayout(isCollapsed: false, width: 280))
        split.captureLayout(into: &captured)
        #expect(captured.sidebar == PaneLayout(isCollapsed: true, width: 280))

        split.navigatorItem.isCollapsed = false
        split.splitView.layoutSubtreeIfNeeded()
        #expect(abs(navigatorWidth(controller) - 280) < 1)
    }

    /// ウィンドウの大きさが変わっても、サイドバーの幅は保たれる（中央の領域が伸び縮みする）。
    @Test func sidebarWidthSurvivesWindowResize() throws {
        let controller = try makeWindowController()
        let window = try #require(controller.window)
        controller.splitViewController.apply(WindowLayout(sidebar: PaneLayout(isCollapsed: false, width: 260)))

        window.setContentSize(NSSize(width: 900, height: 600))
        controller.splitViewController.splitView.layoutSubtreeIfNeeded()

        #expect(abs(navigatorWidth(controller) - 260) < 1)
    }

    @Test func emptyLayoutKeepsDefaults() throws {
        let controller = try makeWindowController()
        let split = controller.splitViewController
        _ = split.view
        split.splitView.layoutSubtreeIfNeeded()
        let defaultWidth = navigatorWidth(controller)

        split.apply(WindowLayout())

        #expect(!split.navigatorItem.isCollapsed)
        #expect(navigatorWidth(controller) == defaultWidth)
        #expect(split.navigatorViewController.selectedNavigatorID == .files)
    }

    @Test func unknownNavigatorIsIgnored() throws {
        let split = try makeWindowController().splitViewController
        split.apply(WindowLayout(selectedNavigator: "search"))
        #expect(split.navigatorViewController.selectedNavigatorID == .files)
    }

    /// インスペクタのない構成では、保存されたインスペクタの値を読み書きしない。
    @Test func layoutWithoutInspectorLeavesInspectorValueUntouched() throws {
        let split = WorkspaceSplitViewController(
            navigator: NavigatorViewController(navigators: [
                .files(
                    session: WorkspaceSession(rootURL: temporaryDirectory, host: try LocalWorkspaceHost(folder: temporaryDirectory)),
                    commands: FileCommandEnvironment(pasteboard: .withUniqueName()) { _ in }
                ),
            ]),
            editorArea: EditorAreaViewController()
        )
        let inspector = PaneLayout(isCollapsed: true, width: 270)

        split.apply(WindowLayout(inspector: inspector))
        var captured = WindowLayout(inspector: inspector)
        split.captureLayout(into: &captured)

        #expect(split.inspectorItem == nil)
        #expect(captured.inspector == inspector)
    }

    /// インスペクタのある構成（フェーズ 3）では、インスペクタの開閉も写して当てる。
    @Test func layoutWithInspectorRoundTrips() throws {
        let inspectorContent = NSViewController()
        inspectorContent.view = NSView()
        let split = WorkspaceSplitViewController(
            navigator: NavigatorViewController(navigators: [
                .files(
                    session: WorkspaceSession(rootURL: temporaryDirectory, host: try LocalWorkspaceHost(folder: temporaryDirectory)),
                    commands: FileCommandEnvironment(pasteboard: .withUniqueName()) { _ in }
                ),
            ]),
            editorArea: EditorAreaViewController(),
            inspector: inspectorContent
        )
        let window = NSWindow(contentViewController: split)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1100, height: 700))
        defer { window.close() }
        let inspectorItem = try #require(split.inspectorItem)

        split.apply(WindowLayout(sidebar: PaneLayout(isCollapsed: false, width: 240), inspector: PaneLayout(isCollapsed: true)))
        var captured = WindowLayout()
        split.captureLayout(into: &captured)

        #expect(inspectorItem.isCollapsed)
        #expect(captured.inspector == PaneLayout(isCollapsed: true, width: nil))
        #expect(captured.sidebar?.isCollapsed == false)
    }

    /// 分割の幅や開閉が変わると、レイアウトの変化として知らせる。
    @Test func splitChangesAreReported() throws {
        let split = try makeWindowController().splitViewController
        _ = split.view
        split.splitView.layoutSubtreeIfNeeded()
        var reports = 0
        split.onLayoutChange = { reports += 1 }

        split.splitView.setPosition(310, ofDividerAt: 0)
        split.splitView.layoutSubtreeIfNeeded()

        #expect(reports > 0)
    }

    @Test func navigatorSelectionChangesAreReported() {
        let files = NavigatorDescriptor(id: .files, title: "Files", symbolName: "folder") { Self.emptyViewController() }
        let changes = NavigatorDescriptor(id: NavigatorID(rawValue: "changes"), title: "Changes", symbolName: "plusminus") {
            Self.emptyViewController()
        }
        let navigator = NavigatorViewController(navigators: [files, changes])
        var reports = 0
        navigator.onSelectedNavigatorChange = { reports += 1 }

        navigator.selectedNavigatorID = changes.id
        navigator.selectedNavigatorID = changes.id                 // 同じ値は変化でない
        navigator.selectedNavigatorID = NavigatorID(rawValue: "x") // 実装済みでない値は無視する

        #expect(reports == 1)
    }

    private static func emptyViewController() -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView()
        return controller
    }

    // MARK: - 開くときと閉じるとき

    /// 保存されたレイアウトを、ウィンドウを出す前に当てる（ちらつかせない）。
    @Test func openingAppliesSavedLayoutBeforePresenting() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        try await saveState(WindowLayout(selectedNavigator: "files", sidebar: PaneLayout(isCollapsed: true, width: 290)), for: folder)

        let controller = try await manager.openWorkspace(at: folder)

        #expect(controller.isPrepared)
        let presentation = try #require(presented.first)
        #expect(presentation.controller === controller)
        #expect(presentation.sidebar == PaneLayout(isCollapsed: true, width: nil))
        #expect(controller.splitViewController.navigatorItem.isCollapsed)
        #expect(controller.stateKeeper.windowState.layout.sidebar == PaneLayout(isCollapsed: true, width: 290))
    }

    @Test func openingRecordsWorkspaceMetadata() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")

        let controller = try await manager.openWorkspace(at: folder)
        await controller.stateKeeper.flush()

        let directory = storage.workspaceDirectoryURL(for: try WorkspaceID(folder: folder))
        let metadata = await StateFile<WorkspaceMetadata>(url: directory.appending(path: "workspace.json")).load()
        #expect(metadata.outcome == .loaded)
        #expect(metadata.value.originalPath == (try WorkspaceID.normalizedPath(of: folder)))
        #expect(metadata.value.lastOpenedAt != nil)
    }

    /// レイアウトを変えて閉じると保存され、もう一度開くと同じレイアウトになる。
    @Test func layoutChangesAreSavedAndRestoredOnReopen() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let first = try await manager.openWorkspace(at: folder)
        let split = first.splitViewController
        split.splitView.setPosition(333, ofDividerAt: 0)
        split.splitView.layoutSubtreeIfNeeded()
        split.navigatorItem.isCollapsed = true
        split.splitView.layoutSubtreeIfNeeded()

        first.window?.close()
        await manager.saveAllWorkspaceStates()

        let saved = try await savedState(for: folder)
        #expect(saved.outcome == .loaded)
        #expect(saved.value.layout.sidebar?.isCollapsed == true)
        #expect(abs((saved.value.layout.sidebar?.width ?? 0) - 333) < 1)
        #expect(saved.value.layout.selectedNavigator == NavigatorID.files.rawValue)

        let second = try await manager.openWorkspace(at: folder)
        #expect(second !== first)
        #expect(second.splitViewController.navigatorItem.isCollapsed)
        second.splitViewController.navigatorItem.isCollapsed = false
        second.splitViewController.splitView.layoutSubtreeIfNeeded()
        #expect(abs(navigatorWidth(second) - 333) < 1)
    }

    /// 終了時の保存は、開いているウィンドウの溜めた変更を待たずに書き、終わるまで待つ。
    @Test func savingAllWritesPendingChangesOfOpenWindows() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let controller = try await manager.openWorkspace(at: folder)
        controller.splitViewController.navigatorItem.isCollapsed = true
        controller.splitViewController.splitView.layoutSubtreeIfNeeded()

        await manager.saveAllWorkspaceStates()

        #expect(try await savedState(for: folder).value.layout.sidebar?.isCollapsed == true)
    }

    /// 状態の読み込みの間に同じフォルダが開かれても、ウィンドウは 1 つのまま。
    @Test func concurrentOpensOfSameFolderShareOneWindow() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")

        let first = Task { ObjectIdentifier(try await manager.openWorkspace(at: folder)) }
        let second = Task {
            ObjectIdentifier(try await manager.openWorkspace(at: folder.appending(path: "../Project", directoryHint: .isDirectory)))
        }
        let (a, b) = try await (first.value, second.value)

        #expect(a == b)
        #expect(manager.windowControllers.count == 1)
        #expect(presented.count == 2)
        #expect(presented.allSatisfy { ObjectIdentifier($0.controller) == a })
    }

    /// 壊れた状態のファイルがあっても、既定のレイアウトで開く。
    @Test func unreadableStateOpensWithDefaultLayout() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let directory = storage.workspaceDirectoryURL(for: try WorkspaceID(folder: folder))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{broken".utf8).write(to: directory.appending(path: "window-state.json"))

        let controller = try await manager.openWorkspace(at: folder)

        #expect(!controller.splitViewController.navigatorItem.isCollapsed)
        #expect(controller.stateKeeper.windowState == WindowState())
    }

    // MARK: - AppKit の復元

    @Test func windowIsRestorableWithRestorationClass() throws {
        let window = try #require(try makeWindowController().window)
        #expect(window.isRestorable)
        #expect(window.restorationClass == WorkspaceWindowRestoration.self)
        #expect(window.identifier == WorkspaceWindowController.restorationIdentifier)
    }

    /// 記録するのはフォルダの正規化パスだけで、安全な復号で読める。
    @Test func restorableStateRecordsOnlyNormalizedFolderPath() throws {
        let controller = try makeWindowController()
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)

        controller.encodeRestorableState(with: archiver)
        archiver.finishEncoding()

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        let folder = try #require(WorkspaceWindowRestoration.folderURL(from: unarchiver))
        #expect(folder.path(percentEncoded: false) == controller.stateKeeper.workspaceID.normalizedPath + "/")
        #expect(folder.path(percentEncoded: false).hasPrefix("/private/"))
    }

    private func restorationState(path: String?) throws -> NSCoder {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        if let path {
            archiver.encode(path as NSString, forKey: WorkspaceWindowController.folderPathRestorationKey)
        }
        archiver.finishEncoding()
        return try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    }

    private func restore(
        identifier: NSUserInterfaceItemIdentifier = WorkspaceWindowController.restorationIdentifier,
        path: String?
    ) async throws -> (window: NSWindow?, calls: Int) {
        let state = try restorationState(path: path)
        var calls = 0
        let window: NSWindow? = await withCheckedContinuation { continuation in
            WorkspaceWindowRestoration.restoreWindow(withIdentifier: identifier, state: state, manager: manager) { window, _ in
                calls += 1
                continuation.resume(returning: window)
            }
        }
        return (window, calls)
    }

    /// 復元では、状態を当てたウィンドウを完了ハンドラに渡し、前面には出さない（AppKit が出す）。
    @Test func restorationCreatesPreparedWindowWithoutPresenting() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        try await saveState(WindowLayout(sidebar: PaneLayout(isCollapsed: true, width: 250)), for: folder)

        let (window, calls) = try await restore(path: try WorkspaceID.normalizedPath(of: folder))

        #expect(calls == 1)
        let controller = try #require(manager.windowControllers.first)
        #expect(window === controller.window)
        #expect(controller.isPrepared)
        #expect(controller.splitViewController.navigatorItem.isCollapsed)
        #expect(presented.isEmpty)
    }

    /// 復元するフォルダが消えていたら、エラーで止まらずに、そのウィンドウだけを開かない。
    @Test func restorationOfMissingFolderOpensNothing() async throws {
        let missing = temporaryDirectory.appending(path: "Deleted", directoryHint: .isDirectory).path(percentEncoded: false)

        let (window, calls) = try await restore(path: missing)

        #expect(calls == 1)
        #expect(window == nil)
        #expect(manager.windowControllers.isEmpty)
        #expect(presented.isEmpty)
    }

    @Test func restorationOfFileInsteadOfFolderOpensNothing() async throws {
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)

        let (window, calls) = try await restore(path: file.path(percentEncoded: false))

        #expect(calls == 1)
        #expect(window == nil)
        #expect(manager.windowControllers.isEmpty)
    }

    @Test func restorationWithoutPathOrWithOtherIdentifierOpensNothing() async throws {
        let folder = try makeFolder("Project").path(percentEncoded: false)

        let withoutPath = try await restore(path: nil)
        let relativePath = try await restore(path: "relative/path")
        let otherIdentifier = try await restore(identifier: NSUserInterfaceItemIdentifier("other"), path: folder)

        #expect(withoutPath.window == nil && withoutPath.calls == 1)
        #expect(relativePath.window == nil && relativePath.calls == 1)
        #expect(otherIdentifier.window == nil && otherIdentifier.calls == 1)
        #expect(manager.windowControllers.isEmpty)
    }

    /// 復元より先に同じフォルダが開かれていたら、そのウィンドウを渡す（2 つにしない）。
    @Test func restorationReusesAlreadyOpenWindow() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let opened = try await manager.openWorkspace(at: folder)

        let (window, _) = try await restore(path: try WorkspaceID.normalizedPath(of: folder))

        #expect(window === opened.window)
        #expect(manager.windowControllers.count == 1)
    }
}
