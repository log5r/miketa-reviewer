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
    private lazy var manager = WorkspaceWindowManager { [unowned self] in presented.append($0) }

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

    private func closeAll() {
        for controller in manager.windowControllers {
            controller.window?.close()
        }
    }

    // MARK: - 同じフォルダ

    @Test func samePathReturnsExistingWindowAndBringsItToFront() throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")

        let first = try manager.openWorkspace(at: folder)
        let second = try manager.openWorkspace(at: folder)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
        #expect(presented.count == 2)
        #expect(presented.allSatisfy { $0 === first })
    }

    @Test func trailingSlashIsTheSameFolder() throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")
        let path = folder.path(percentEncoded: false)
        let withoutSlash = URL(filePath: path.hasSuffix("/") ? String(path.dropLast()) : path, directoryHint: .notDirectory)
        let withSlash = URL(filePath: withoutSlash.path(percentEncoded: false) + "/")

        let first = try manager.openWorkspace(at: withoutSlash)
        let second = try manager.openWorkspace(at: withSlash)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
    }

    @Test func symbolicLinkIsTheSameFolder() throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")
        let link = temporaryDirectory.appending(path: "Link", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        let first = try manager.openWorkspace(at: folder)
        let second = try manager.openWorkspace(at: link)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
    }

    @Test func pathDifferingOnlyInCaseIsTheSameFolder() throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")
        let caseSensitive = try temporaryDirectory
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        // 大文字小文字を区別するボリュームでは、別の名前は別のフォルダ（存在しない）になるので確かめられない
        try #require(caseSensitive == false, "The temporary directory is on a case-sensitive volume")
        let differentCase = temporaryDirectory.appending(path: "PROJECT", directoryHint: .isDirectory)

        let first = try manager.openWorkspace(at: folder)
        let second = try manager.openWorkspace(at: differentCase)

        #expect(first === second)
        #expect(manager.windowControllers.count == 1)
    }

    @Test func parentRelativePathIsTheSameFolder() throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")
        _ = try makeFolder("Other")
        let viaParent = temporaryDirectory.appending(path: "Other/../Project", directoryHint: .isDirectory)
        #expect(viaParent.path(percentEncoded: false).contains("/Other/../Project"))

        let first = try manager.openWorkspace(at: folder)
        let second = try manager.openWorkspace(at: viaParent)

        #expect(first === second)
    }

    // MARK: - 別のフォルダ

    @Test func differentFoldersGetDifferentWindows() throws {
        defer { closeAll() }
        let a = try makeFolder("A")
        let b = try makeFolder("B")

        let first = try manager.openWorkspace(at: a)
        let second = try manager.openWorkspace(at: b)

        #expect(first !== second)
        #expect(manager.windowControllers.count == 2)
        #expect(first.session.rootURL != second.session.rootURL)
    }

    @Test func nestedFolderIsADifferentFolder() throws {
        defer { closeAll() }
        let parent = try makeFolder("Parent")
        let child = try makeFolder("Parent/Child")

        let first = try manager.openWorkspace(at: parent)
        let second = try manager.openWorkspace(at: child)

        #expect(first !== second)
        #expect(manager.windowControllers.count == 2)
    }

    // MARK: - 閉じる

    @Test func closingWindowRemovesItFromManagement() throws {
        defer { closeAll() }
        let a = try makeFolder("A")
        let b = try makeFolder("B")
        let first = try manager.openWorkspace(at: a)
        let second = try manager.openWorkspace(at: b)

        first.window?.close()

        #expect(manager.windowControllers.count == 1)
        #expect(manager.windowControllers.first === second)
        #expect(manager.windowController(for: first.folderIdentity) == nil)
    }

    @Test func reopeningAfterCloseCreatesNewWindow() throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")
        let first = try manager.openWorkspace(at: folder)
        first.window?.close()

        let second = try manager.openWorkspace(at: folder)

        #expect(first !== second)
        #expect(manager.windowControllers.count == 1)
    }

    // MARK: - セッション（T07）

    @Test func openingStartsSessionWithLocalHostAndReadsFolder() async throws {
        defer { closeAll() }
        let folder = try makeFolder("Project")
        try Data("x".utf8).write(to: folder.appending(path: "README.md"))
        try FileManager.default.createDirectory(at: folder.appending(path: ".git"), withIntermediateDirectories: true)

        let session = try manager.openWorkspace(at: folder).session
        await waitUntil { session.watchStatus != .starting }
        await session.fileTree.waitForPendingLoads()

        #expect(session.watchStatus == .watching)
        let host = try #require(session.host as? LocalWorkspaceHost)
        #expect(host.rootURL.standardizedFileURL == session.rootURL.standardizedFileURL)
        #expect(session.fileTree.root.children?.map(\.name) == ["README.md"])
    }

    @Test func closingWindowClosesSession() async throws {
        let folder = try makeFolder("Project")
        let controller = try manager.openWorkspace(at: folder)
        let session = controller.session
        await waitUntil { session.watchStatus != .starting }

        controller.window?.close()

        #expect(session.watchStatus == .closed)
        await session.waitUntilClosed()
    }

    /// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 10 秒）
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - 受け付けない URL

    @Test func rejectsFile() throws {
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)

        #expect(throws: WorkspaceFolder.ResolutionError.notAFolder(file)) {
            try self.manager.openWorkspace(at: file)
        }
        #expect(manager.windowControllers.isEmpty)
        #expect(presented.isEmpty)
    }

    @Test func rejectsSymbolicLinkToFile() throws {
        let file = temporaryDirectory.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: file)
        let link = temporaryDirectory.appending(path: "FileLink", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        #expect(throws: WorkspaceFolder.ResolutionError.notAFolder(link)) {
            try self.manager.openWorkspace(at: link)
        }
        #expect(manager.windowControllers.isEmpty)
    }

    @Test func rejectsMissingFolder() {
        let missing = temporaryDirectory.appending(path: "Missing", directoryHint: .isDirectory)

        #expect(throws: WorkspaceFolder.ResolutionError.unreachable(missing)) {
            try self.manager.openWorkspace(at: missing)
        }
        #expect(manager.windowControllers.isEmpty)
    }

    @Test func rejectsNonFileURL() throws {
        let url = try #require(URL(string: "https://example.com/folder/"))

        #expect(throws: WorkspaceFolder.ResolutionError.notAFileURL(url)) {
            try self.manager.openWorkspace(at: url)
        }
        #expect(manager.windowControllers.isEmpty)
    }

    // MARK: - ウィンドウ（WS-03）

    @Test func windowShowsFolderNameAndProxyIcon() throws {
        defer { closeAll() }
        let folder = try makeFolder("My Project")
        let link = temporaryDirectory.appending(path: "Alias Name", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)

        let controller = try manager.openWorkspace(at: link)
        let window = try #require(controller.window)

        // シンボリックリンクから開いても、リンク先のフォルダの名前と場所になる
        #expect(window.title == "My Project")
        #expect(window.representedURL?.lastPathComponent == "My Project")
        #expect(controller.session.rootURL.path(percentEncoded: false).hasPrefix("/private/"))
        #expect(controller.session.rootURL.hasDirectoryPath)
        #expect(window.accessibilityIdentifier() == WorkspaceWindowController.windowAccessibilityIdentifier)
        #expect(!window.isReleasedWhenClosed)
    }
}
