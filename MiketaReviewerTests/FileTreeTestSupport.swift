import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Synchronization
import WorkspaceKit

/// メモリ上の一覧。`FileTree` だけを相手にするテストで使う（呼び出し元の実行場所で動く）
final class InMemoryFileListing: FileListing {
    private let directories = Mutex<[WorkspacePath: [FileEntry]]>([.root: []])

    func addFile(_ path: String, size: Int64 = 0) {
        add(FileEntry(path: WorkspacePath(path)!, kind: .file, stamp: FileStamp(modificationSeconds: 0, modificationNanoseconds: 0, size: size)))
    }

    func addDirectory(_ path: String) {
        let path = WorkspacePath(path)!
        add(FileEntry(path: path, kind: .directory))
        directories.withLock { $0[path] = $0[path] ?? [] }
    }

    func remove(_ path: String) {
        let path = WorkspacePath(path)!
        directories.withLock { directories in
            guard let parent = path.parent else { return }
            directories[parent]?.removeAll { $0.path == path }
        }
    }

    private func add(_ entry: FileEntry) {
        directories.withLock { directories in
            guard let parent = entry.path.parent else { return }
            directories[parent, default: []].removeAll { $0.path == entry.path }
            directories[parent, default: []].append(entry)
        }
    }

    func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry] {
        guard let entries = directories.withLock({ $0[path] }) else { throw WorkspaceError.itemNotFound(path) }
        return entries
    }

    func entry(at path: WorkspacePath) async throws -> FileEntry? {
        guard let parent = path.parent else { return FileEntry(path: .root, kind: .directory) }
        return directories.withLock { $0[parent]?.first { $0.path == path } }
    }

    func walk(from path: WorkspacePath, skippingDirectoriesNamed: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// 受け取ったファイルを開く要求を記録する受け手
@MainActor
final class RecordingOpenHandler: FileOpenRequestHandling {
    private(set) var requests: [FileOpenRequest] = []

    func handleOpenRequest(_ request: FileOpenRequest) {
        requests.append(request)
    }
}

/// 一時フォルダに作ったワークスペースと、そのファイルツリーの画面（画面には出さない）
@MainActor
final class FileNavigatorFixture {
    let folder: URL
    /// ゴミ箱に入れた項目の移し先（ユーザーのゴミ箱に触れない。設計書 10.2）
    let trashDirectory: URL
    let session: WorkspaceSession
    let controller: FileNavigatorViewController
    let window: NSWindow
    let openHandler = RecordingOpenHandler()
    /// ファイル操作の確認と失敗の知らせ（画面に出さない）
    let prompter = FakeFileOperationPrompter()
    /// パスのコピーで書く、名前つきの専用のペーストボード
    let pasteboard = NSPasteboard.withUniqueName()
    /// Finder に表示で渡された URL
    var revealedURLs: [[URL]] { revealRecorder.calls }
    private let revealRecorder = RevealRecorder()

    private final class RevealRecorder {
        var calls: [[URL]] = []
    }

    /// `folder` に `files`（末尾が `/` ならフォルダ）を作り、ツリーのルートを読んで表示する
    init(files: [String], in parent: URL) async throws {
        let unique = UUID().uuidString.prefix(8)
        folder = parent.appending(path: "Workspace-\(unique)", directoryHint: .isDirectory)
        trashDirectory = parent.appending(path: "Trash-\(unique)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files {
            try Self.create(file, in: folder)
        }
        // セッションは始めない（監視しない）。変化はテストが `FileTree.apply(_:)` で渡す
        session = WorkspaceSession(rootURL: folder, host: try LocalWorkspaceHost(folder: folder, trashDirectory: trashDirectory))
        session.fileOpenHandler = openHandler
        let recorder = revealRecorder
        var commands = FileCommandEnvironment(pasteboard: pasteboard) { recorder.calls.append($0) }
        commands.fileOperationPrompter = prompter
        controller = FileNavigatorViewController(session: session, commands: commands)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 300, height: 400))
        session.fileTree.loadRoot()
        await settle()
    }

    /// `relative`（末尾が `/` ならフォルダ）を `folder` に作る
    static func create(_ relative: String, in folder: URL) throws {
        if relative.hasSuffix("/") {
            try FileManager.default.createDirectory(
                at: folder.appending(path: String(relative.dropLast()), directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
        } else {
            let url = folder.appending(path: relative, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
    }

    var outlineView: FileTreeOutlineView { controller.outlineView }
    var tree: FileTree { session.fileTree }

    /// 読み込みが落ち着くのを待ち、差を画面に反映する
    func settle() async {
        await tree.waitForPendingLoads()
        controller.applyModelChanges()
    }

    /// キーボードで選択を移した後の待ち（`settlingTask`）が終わるまで待つ。時間では区切らない
    func settleKeyboardSelection() async {
        var finished: Task<Void, Never>?
        while let task = controller.settlingTask, task != finished {
            await task.value
            finished = task
        }
    }

    /// 表示している行の相対パス（表示順）
    var rowPaths: [String] {
        (0..<outlineView.numberOfRows).compactMap { (outlineView.item(atRow: $0) as? FileTreeNode)?.path.description }
    }

    func row(of path: String) -> Int {
        guard let node = tree.node(at: WorkspacePath(path)!) else { return -1 }
        return outlineView.row(forItem: node)
    }

    /// `paths` の行を選ぶ（プログラムによる選択）
    func select(_ paths: [String]) {
        outlineView.selectRowIndexes(IndexSet(paths.map(row(of:))), byExtendingSelection: false)
    }

    /// ユーザーが三角かキーボードで展開したときと同じく、アウトラインに展開を求める
    func expandAsUser(_ path: String) async {
        guard let node = tree.node(at: WorkspacePath(path)!) else { return }
        outlineView.expandItem(node)
        await settle()
    }

    /// 外部での変化を、監視から届いたときと同じくモデルに渡す
    func notifyChange(_ paths: [String]) async {
        tree.apply(WorkspaceChangeSet(paths.map { FileSystemEvent(path: WorkspacePath($0)!, scope: .item) }))
        await settle()
    }

    func tearDown() {
        window.close()
        pasteboard.releaseGlobally()
        session.close()
        try? FileManager.default.removeItem(at: trashDirectory)
    }
}

/// 答えを決めておくファイル操作の確認（本物のアラートを出さない）。尋ねられた内容と知らせを記録する
@MainActor
final class FakeFileOperationPrompter: FileOperationPrompting {
    struct TrashConfirmation: Equatable {
        var itemNames: [String]
        var unsavedDocumentNames: [String]
    }

    /// ゴミ箱に入れる確認の答え
    var confirmsMoveToTrash = true
    /// ゴミ箱に入れる確認を尋ねられたときに呼ぶ（確認の間の状態を確かめる）
    var onConfirmMoveToTrash: (@MainActor () async -> Void)?
    private(set) var trashConfirmations: [TrashConfirmation] = []
    private(set) var failures: [ErrorPresenter.Content] = []

    func confirmMoveToTrash(itemNames: [String], unsavedDocumentNames: [String], on window: NSWindow) async -> Bool {
        trashConfirmations.append(TrashConfirmation(itemNames: itemNames, unsavedDocumentNames: unsavedDocumentNames))
        await onConfirmMoveToTrash?()
        return confirmsMoveToTrash
    }

    func reportFailure(_ content: ErrorPresenter.Content, on window: NSWindow) async {
        failures.append(content)
    }
}

/// キーボードのイベントを作る
@MainActor
enum KeyEvents {
    static let downArrowKeyCode: UInt16 = 125

    static func key(
        _ type: NSEvent.EventType, characters: String, keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false, window: NSWindow? = nil
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: isARepeat, keyCode: keyCode
        )!
    }

    static func downArrow(_ type: NSEvent.EventType = .keyDown, modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false, window: NSWindow? = nil) -> NSEvent {
        let arrow = String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)
        return key(type, characters: arrow, keyCode: downArrowKeyCode, modifiers: modifiers.union([.numericPad, .function]), isARepeat: isARepeat, window: window)
    }

    static func space(window: NSWindow? = nil) -> NSEvent {
        key(.keyDown, characters: " ", keyCode: 49, window: window)
    }

    static func returnKey(modifiers: NSEvent.ModifierFlags = [], window: NSWindow? = nil) -> NSEvent {
        key(.keyDown, characters: "\r", keyCode: 36, modifiers: modifiers, window: window)
    }

    static func enter(window: NSWindow? = nil) -> NSEvent {
        key(.keyDown, characters: "\u{3}", keyCode: 76, modifiers: .numericPad, window: window)
    }

    /// ⌫（Delete）
    static func delete(modifiers: NSEvent.ModifierFlags = [], window: NSWindow? = nil) -> NSEvent {
        key(.keyDown, characters: "\u{7F}", keyCode: 51, modifiers: modifiers, window: window)
    }
}
