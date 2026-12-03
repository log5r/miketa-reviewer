import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ツリーの展開状態の保存と復元（WS-05、設計書 7.2）。ウィンドウは作るが画面には出さない。
@MainActor
final class FileTreeStateRestorationTests {
    private let temporaryDirectory: URL
    private let storage: StateStorage
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "FileTreeStateRestorationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// `files`（末尾が `/` ならフォルダ）を持つフォルダ
    private func makeFolder(_ files: [String]) throws -> WorkspaceFolder {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for file in files {
            try FileNavigatorFixture.create(file, in: url)
        }
        return try WorkspaceFolder(resolving: url)
    }

    private func stateFile(for folder: WorkspaceFolder) -> StateFile<WindowState> {
        StateFile(url: storage.workspaceDirectoryURL(for: folder.workspaceID)
            .appending(path: "window-state.json", directoryHint: .notDirectory))
    }

    /// 状態を読み、ルートと展開した階層を読み終えたウィンドウ（監視はしない）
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
        controller.session.fileTree.loadRoot()
        await controller.session.fileTree.waitForPendingLoads()
        return controller
    }

    private func close(_ controller: WorkspaceWindowController) async {
        controller.window?.close()
        controller.session.close()
        await controller.stateKeeper.flush()
    }

    private func fileNavigator(of controller: WorkspaceWindowController) throws -> FileNavigatorViewController {
        _ = controller.window?.contentView
        return try #require(controller.splitViewController.navigatorViewController.selectedContentViewController as? FileNavigatorViewController)
    }

    @Test func expandedFoldersAreRestoredAndMissingOnesAreIgnored() async throws {
        let folder = try makeFolder(["A/B/c.txt", "A/d.txt", "D/e.txt", "z.txt"])
        try await stateFile(for: folder).save(WindowState(layout: WindowLayout(), fileTree: FileTreeState(expandedPaths: [
            path("A"), path("A/B"), path("Gone"), path("A/Missing"), path("Gone/Deeper"),
        ])))

        let controller = try await openWindow(folder)

        // 存在しなくなったフォルダは、親を読んだ時点で除かれる
        #expect(controller.session.fileTree.expandedPaths == [path("A"), path("A/B")])
        let navigator = try fileNavigator(of: controller)
        navigator.applyModelChanges()
        let rows = (0..<navigator.outlineView.numberOfRows).compactMap {
            (navigator.outlineView.item(atRow: $0) as? FileTreeNode)?.path.description
        }
        #expect(rows == ["A", "A/B", "A/B/c.txt", "A/d.txt", "D", "z.txt"])

        // 除いた後の集合が保存される
        await close(controller)
        #expect(await stateFile(for: folder).load().value.fileTree.expandedPaths == [path("A"), path("A/B")])
    }

    /// 展開と折りたたみは、閉じるのを待たずに購読が状態に写す（設計書 7.2）。購読の配送を `waitForSubscribedState` で待ち、
    /// 実時間では待たない
    @Test(.timeLimit(.minutes(1))) func expandingAndCollapsingIsSavedAndRestored() async throws {
        let folder = try makeFolder(["A/B/c.txt", "D/e.txt"])
        let first = try await openWindow(folder)
        let tree = first.session.fileTree
        tree.expand(try #require(tree.node(at: path("A"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("A/B"))))
        tree.expand(try #require(tree.node(at: path("D"))))
        await tree.waitForPendingLoads()
        let expanded: Set = [path("A"), path("A/B"), path("D")]
        await first.waitForSubscribedState { $0.fileTree.expandedPaths == expanded }
        tree.collapse(try #require(tree.node(at: path("D"))))
        // 購読が変化を保存の対象に写す。書くのは購読が写した状態（閉じるときの recordCurrentState() を通さない）
        let collapsed: Set = [path("A"), path("A/B")]
        await first.waitForSubscribedState { $0.fileTree.expandedPaths == collapsed }
        await first.stateKeeper.flush()
        #expect(await stateFile(for: folder).load().value.fileTree.expandedPaths == [path("A"), path("A/B")])
        await close(first)

        let second = try await openWindow(folder)

        #expect(second.session.fileTree.expandedPaths == [path("A"), path("A/B")])
        #expect(second.session.fileTree.node(at: path("A/B"))?.children?.map(\.name) == ["c.txt"])
        await close(second)
    }

    /// 折りたたんだ親の配下の展開状態は、親を開き直すまで残す（NSOutlineView と同じ）
    @Test func expansionUnderCollapsedFolderIsKept() async throws {
        let folder = try makeFolder(["A/B/c.txt"])
        let first = try await openWindow(folder)
        let tree = first.session.fileTree
        tree.expand(try #require(tree.node(at: path("A"))))
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: path("A/B"))))
        await tree.waitForPendingLoads()
        tree.collapse(try #require(tree.node(at: path("A"))))
        await close(first)

        #expect(await stateFile(for: folder).load().value.fileTree.expandedPaths == [path("A/B")])

        let second = try await openWindow(folder)
        let a = try #require(second.session.fileTree.node(at: path("A")))
        #expect(!a.isExpanded)
        second.session.fileTree.expand(a)
        await second.session.fileTree.waitForPendingLoads()
        #expect(second.session.fileTree.node(at: path("A/B"))?.isExpanded == true)
        await close(second)
    }

    /// 復元する前の空の状態で、保存済みの展開状態を上書きしない
    @Test func savedStateIsNotOverwrittenBeforeRestoring() async throws {
        let folder = try makeFolder(["A/b.txt"])
        try await stateFile(for: folder).save(WindowState(layout: WindowLayout(), fileTree: FileTreeState(expandedPaths: [path("A")])))

        let controller = try await openWindow(folder)
        await close(controller)

        #expect(await stateFile(for: folder).load().value.fileTree.expandedPaths == [path("A")])
    }
}
