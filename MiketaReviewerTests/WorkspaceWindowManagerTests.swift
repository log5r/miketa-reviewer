import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// フォルダとウィンドウの対応（WS-01、WS-02）。ウィンドウは作るが画面には出さない。
@MainActor
final class WorkspaceWindowManagerTests {
    private let temporaryDirectory: URL
    /// `presentWindow` に渡されたウィンドウ（前面に出そうとした順）
    private var presented: [WorkspaceWindowController] = []
    private lazy var manager = WorkspaceWindowManager(
        stateStorage: StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory)),
        // 信頼確認は WorkspaceTrustTests で確かめる
        trustPolicy: .assumeTrusted,
        settings: EditorTestSupport.makeSettings()
    ) { [unowned self] in presented.append($0) }

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "WorkspaceWindowManagerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    /// ウィンドウを閉じ、始まった状態の保存が終わるまで待つ（一時ディレクトリを消した後に書かれないように）
    private func closeAll() async {
        for controller in manager.windowControllers {
            controller.window?.close()
        }
        await manager.saveAllWorkspaceStates()
    }

    // MARK: - 同じフォルダ

    @Test func samePathReturnsExistingWindowAndBringsItToFront() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")

        let first = try await manager.openWorkspace(at: folder)
        let second = try await manager.openWorkspace(at: folder)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
        #expect(presented.count == 2)
        #expect(presented.allSatisfy { $0 === first })
    }

    @Test func trailingSlashIsTheSameFolder() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let path = folder.path(percentEncoded: false)
        let withoutSlash = URL(filePath: path.hasSuffix("/") ? String(path.dropLast()) : path, directoryHint: .notDirectory)
        let withSlash = URL(filePath: withoutSlash.path(percentEncoded: false) + "/")

        let first = try await manager.openWorkspace(at: withoutSlash)
        let second = try await manager.openWorkspace(at: withSlash)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
    }

    @Test func symbolicLinkIsTheSameFolder() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let link = temporaryDirectory.appending(path: "Link", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        let first = try await manager.openWorkspace(at: folder)
        let second = try await manager.openWorkspace(at: link)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
    }

    @Test func pathDifferingOnlyInCaseIsTheSameFolder() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let caseSensitive = try temporaryDirectory
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        // 大文字小文字を区別するボリュームでは、別の名前は別のフォルダ（存在しない）になるので確かめられない
        try #require(caseSensitive == false, "The temporary directory is on a case-sensitive volume")
        let differentCase = temporaryDirectory.appending(path: "PROJECT", directoryHint: .isDirectory)

        let first = try await manager.openWorkspace(at: folder)
        let second = try await manager.openWorkspace(at: differentCase)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
    }

    @Test func parentRelativePathIsTheSameFolder() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        _ = try makeFolder("Other")
        let viaParent = temporaryDirectory.appending(path: "Other/../Project", directoryHint: .isDirectory)
        #expect(viaParent.path(percentEncoded: false).contains("/Other/../Project"))

        let first = try await manager.openWorkspace(at: folder)
        let second = try await manager.openWorkspace(at: viaParent)

        #expect(first === second)
    }

    // MARK: - 別のフォルダ

    @Test func differentFoldersGetDifferentWindows() async throws {
        defer { await closeAll() }
        let a = try makeFolder("A")
        let b = try makeFolder("B")

        let first = try await manager.openWorkspace(at: a)
        let second = try await manager.openWorkspace(at: b)

        #expect(first !== second)
        #expect(manager.windowControllers.count == 2)
        #expect(first.session.rootURL != second.session.rootURL)
    }

    @Test func nestedFolderIsADifferentFolder() async throws {
        defer { await closeAll() }
        let parent = try makeFolder("Parent")
        let child = try makeFolder("Parent/Child")

        let first = try await manager.openWorkspace(at: parent)
        let second = try await manager.openWorkspace(at: child)

        #expect(first !== second)
        #expect(manager.windowControllers.count == 2)
    }

    // MARK: - 閉じる

    @Test func closingWindowRemovesItFromManagement() async throws {
        defer { await closeAll() }
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let first = try await manager.openWorkspace(at: a)
        let second = try await manager.openWorkspace(at: b)

        first.window?.close()

        #expect(manager.windowControllers.count == 1)
        #expect(manager.windowControllers.first === second)
        #expect(manager.windowController(for: first.folderIdentity) == nil)
    }

    @Test func reopeningAfterCloseCreatesNewWindow() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        let first = try await manager.openWorkspace(at: folder)
        first.window?.close()

        let second = try await manager.openWorkspace(at: folder)

        #expect(first !== second)
        #expect(manager.windowControllers.count == 1)
    }

    /// 閉じてすぐに開き直すと、閉じたウィンドウの状態の保存が終わってから読む（設計書 7.2）。待つことそのものは
    /// `WorkspaceStateKeeperTests` で書き込みを止めて確かめる。ここではマネージャを通した流れで、閉じたときの状態が読まれることを見る
    @Test(.timeLimit(.minutes(5))) func reopeningRightAfterCloseReadsTheClosingWindowsState() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        try FileNavigatorFixture.create("A/b.txt", in: folder)
        let first = try await manager.openWorkspace(at: folder)
        let tree = first.session.fileTree
        await tree.waitForPendingLoads()
        tree.expand(try #require(tree.node(at: WorkspacePath("A")!)))
        await first.waitForSubscribedState { $0.fileTree.expandedPaths == [WorkspacePath("A")!] }

        first.window?.close()
        let second = try await manager.openWorkspace(at: folder)

        #expect(second !== first)
        #expect(second.stateKeeper.windowState.fileTree.expandedPaths == [WorkspacePath("A")!])
    }

    // MARK: - セッション（T07）

    @Test func openingStartsSessionWithLocalHostAndReadsFolder() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        try Data("x".utf8).write(to: folder.appending(path: "README.md"))
        try FileManager.default.createDirectory(at: folder.appending(path: ".git"), withIntermediateDirectories: true)

        let session = try await manager.openWorkspace(at: folder).session
        await waitUntil { session.watchStatus != .starting }
        await session.fileTree.waitForPendingLoads()

        #expect(session.watchStatus == .watching)
        let host = try #require(session.host as? LocalWorkspaceHost)
        #expect(host.rootURL.standardizedFileURL == session.rootURL.standardizedFileURL)
        #expect(session.fileTree.root.children?.map(\.name) == ["README.md"])
    }

    @Test func closingWindowClosesSession() async throws {
        let folder = try makeFolder("Project")
        let controller = try await manager.openWorkspace(at: folder)
        let session = controller.session
        await waitUntil { session.watchStatus != .starting }

        controller.window?.close()

        #expect(session.watchStatus == .closed)
        await session.waitUntilClosed()
        await manager.saveAllWorkspaceStates()
    }

    /// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 10 秒）
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - 受け付けない URL

    @Test func rejectsFile() async throws {
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)

        await #expect(throws: WorkspaceFolder.ResolutionError.notAFolder(file)) {
            _ = try await self.manager.openWorkspace(at: file)
        }
        #expect(manager.windowControllers.isEmpty)
        #expect(presented.isEmpty)
    }

    @Test func rejectsSymbolicLinkToFile() async throws {
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)
        let link = temporaryDirectory.appending(path: "FileLink", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        await #expect(throws: WorkspaceFolder.ResolutionError.notAFolder(link)) {
            _ = try await self.manager.openWorkspace(at: link)
        }
        #expect(manager.windowControllers.isEmpty)
    }

    @Test func rejectsMissingFolder() async {
        let missing = temporaryDirectory.appending(path: "Missing", directoryHint: .isDirectory)

        await #expect(throws: WorkspaceFolder.ResolutionError.unreachable(missing)) {
            _ = try await self.manager.openWorkspace(at: missing)
        }
        #expect(manager.windowControllers.isEmpty)
    }

    @Test func rejectsNonFileURL() async throws {
        let url = try #require(URL(string: "https://example.com/folder/"))

        await #expect(throws: WorkspaceFolder.ResolutionError.notAFileURL(url)) {
            _ = try await self.manager.openWorkspace(at: url)
        }
        #expect(manager.windowControllers.isEmpty)
    }

    // MARK: - ウィンドウ（WS-03）

    @Test func windowShowsFolderNameAndProxyIcon() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("My Project")
        let link = temporaryDirectory.appending(path: "Alias Name", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        let controller = try await manager.openWorkspace(at: link)
        let window = try #require(controller.window)

        // シンボリックリンクから開いても、リンク先のフォルダの名前と場所になる
        #expect(window.title == "My Project")
        #expect(window.representedURL?.lastPathComponent == "My Project")
        #expect(controller.session.rootURL.path(percentEncoded: false).hasPrefix("/private/"))
        #expect(controller.session.rootURL.hasDirectoryPath)
        #expect(window.accessibilityIdentifier() == WorkspaceWindowController.windowAccessibilityIdentifier)
        #expect(!window.isReleasedWhenClosed)
    }

    // MARK: - 開いたことの知らせ（T04。最近のフォルダへの記録、ウェルカムウィンドウを閉じる）

    /// 開いたとき（開いていたフォルダを前面に出したときも）に、前面に出した後で知らせる。
    @Test func openingNotifiesAfterPresentingIncludingExistingWindow() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        var opened: [(controller: WorkspaceWindowController, presentedCount: Int)] = []
        manager.onDidOpenWorkspace = { [unowned self] controller in
            opened.append((controller, presented.count))
        }

        let first = try await manager.openWorkspace(at: folder)
        let second = try await manager.openWorkspace(at: folder)

        #expect(opened.count == 2)
        #expect(opened.allSatisfy { $0.controller === first && first === second })
        #expect(opened.map(\.presentedCount) == [1, 2])
    }

    /// まだ判定していないフォルダを開くと、ウィンドウを出し、開いたことを知らせ（ウェルカムウィンドウが閉じる）、
    /// その後で信頼の確認を求める（T05 と組み合わせたときの順序。確認とウェルカムウィンドウが重ならない）。
    @Test func openingNotifiesBeforeAskingForTrust() async throws {
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "TrustState", directoryHint: .isDirectory))
        let prompter = FakeTrustPrompter()
        prompter.holdsDecision = true
        var events: [String] = []
        let trustingManager = WorkspaceWindowManager(
            stateStorage: storage,
            trustPolicy: .ask(store: WorkspaceTrustStore(storage: storage), prompter: prompter),
            settings: EditorTestSupport.makeSettings()
        ) { _ in events.append("present(asked: \(prompter.decisionRequests.count))") }
        trustingManager.onDidOpenWorkspace = { _ in events.append("opened(asked: \(prompter.decisionRequests.count))") }

        let controller = try await trustingManager.openWorkspace(at: try makeFolder("Untrusted"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while prompter.decisionRequests.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(events == ["present(asked: 0)", "opened(asked: 0)"])
        #expect(prompter.decisionRequests == [controller.window?.title])

        // 片付け: 確認に答えずに閉じ、始まった状態の保存が終わるまで待つ
        prompter.answerPendingDecision(nil)
        controller.window?.close()
        await trustingManager.saveAllWorkspaceStates()
    }

    /// AppKit の復元は利用者が開く操作ではないので、知らせない（最近のフォルダに記録しない）。
    @Test func restoringDoesNotNotify() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Project")
        var openedCount = 0
        manager.onDidOpenWorkspace = { _ in openedCount += 1 }

        _ = try await manager.restoreWorkspace(at: folder)

        #expect(openedCount == 0)
        #expect(manager.windowControllers.count == 1)
    }

    /// 開けなかったときは知らせない。
    @Test func failingToOpenDoesNotNotify() async {
        var openedCount = 0
        manager.onDidOpenWorkspace = { _ in openedCount += 1 }
        let missing = temporaryDirectory.appending(path: "Missing", directoryHint: .isDirectory)

        _ = try? await manager.openWorkspace(at: missing)

        #expect(openedCount == 0)
    }

    /// `.git` のないフォルダも、ほかのフォルダと同じように開く（WS-06）。
    @Test func folderWithoutGitOpens() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Plain Folder")
        try Data("hello".utf8).write(to: folder.appending(path: "README.txt", directoryHint: .notDirectory))

        let controller = try await manager.openWorkspace(at: folder)

        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: ".git").path(percentEncoded: false)))
        #expect(controller.window?.title == "Plain Folder")
        #expect(presented.count == 1)
    }
}
