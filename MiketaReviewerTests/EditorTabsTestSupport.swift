import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 一時フォルダに作ったワークスペースと、中央のタブの画面（画面には出さない）
@MainActor
final class EditorTabsFixture {
    let folder: URL
    let session: WorkspaceSession
    let tabs: EditorTabsViewController
    let window: NSWindow
    let settings: AppSettings
    /// パスのコピーなどで使う、名前つきの専用のペーストボード
    let pasteboard = NSPasteboard.withUniqueName()
    private let recorder = Recorder()

    private final class Recorder {
        var openedWithDefaultApp: [URL] = []
    }

    /// デフォルトのアプリで開くに渡された URL
    var openedWithDefaultApp: [URL] { recorder.openedWithDefaultApp }
    var documents: OpenDocuments { session.documents }

    /// `files`（相対パスと中身）を `parent` の下に作る。`settings` を省くと、この画面だけの設定を作る
    init(files: [String: Data], in parent: URL, settings: AppSettings? = nil) throws {
        self.settings = settings ?? EditorTestSupport.makeSettings()
        folder = parent.appending(path: "Workspace-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, data) in files {
            try Self.write(data, to: path, in: folder)
        }
        // セッションは始めない（監視しない）
        session = WorkspaceSession(rootURL: folder, host: try LocalWorkspaceHost(folder: folder))
        var commands = FileCommandEnvironment(pasteboard: pasteboard) { _ in }
        let recorder = recorder
        commands.openWithDefaultApp = { recorder.openedWithDefaultApp.append($0) }
        tabs = EditorTabsViewController(
            documents: session.documents,
            settings: self.settings,
            locator: WorkspaceFileLocator(session: session),
            commands: commands
        )
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = tabs
        window.setContentSize(NSSize(width: 800, height: 500))
        tabs.startObserving()
    }

    static func write(_ data: Data, to relative: String, in folder: URL) throws {
        let url = folder.appending(path: relative, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    static func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// 開く要求と同じく開き、読み込みが落ち着くまで待って画面に写す
    @discardableResult
    func open(_ path: String, _ presentation: FileOpenRequest.Presentation) async -> OpenDocument {
        let document = documents.open(Self.path(path), presentation: presentation)
        await settle()
        return document
    }

    /// 読み込みが落ち着くのを待ち、モデルを画面に写してレイアウトする
    func settle() async {
        await documents.waitForPendingLoads()
        tabs.applyModelChanges()
        for controller in tabs.documentViewControllers where controller.isViewLoaded {
            controller.applyModelChanges()
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func controller(for document: OpenDocument) throws -> DocumentViewController {
        let controller = try #require(tabs.documentViewController(for: document))
        _ = controller.view
        return controller
    }

    /// タブバーのタブの名前（左から）
    var tabNames: [String] { tabs.tabBar.tabViews.map(\.item.name) }

    func tearDown() {
        window.close()
        pasteboard.releaseGlobally()
        session.close()
    }
}

/// マウスのイベントを作る
@MainActor
enum MouseEvents {
    static func down(clickCount: Int, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1
        )!
    }
}

/// 手で進める待ち（読み込み中の印の `DocumentLoadingView.Sleep`）。`fire()` を呼ぶまで待ちは終わらない。
/// 実時間に依存せずに、待ちの前と後を確かめる
@MainActor
final class ManualSleeper {
    /// 求められた待ちの時間（求められた順）
    private(set) var requested: [Duration] = []
    private var sleepers: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var sleep: DocumentLoadingView.Sleep {
        { [self] duration in
            requested.append(duration)
            await withCheckedContinuation { continuation in
                sleepers.append(continuation)
                let ready = waiters
                waiters.removeAll()
                ready.forEach { $0.resume() }
            }
        }
    }

    /// 待ちが 1 つ以上始まるまで待つ
    func waitUntilSleeping() async {
        guard sleepers.isEmpty else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// 始まっている待ちをすべて終える（時間が来たのと同じ）
    func fire() {
        let ready = sleepers
        sleepers.removeAll()
        ready.forEach { $0.resume() }
    }
}

/// 開くまで読み込みを止めておく門
actor ReadGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        let ready = waiting
        waiting.removeAll()
        ready.forEach { $0.resume() }
    }
}

/// `gate` を開くまで `readFile` を終えないホスト（ほかは `base` に任せる）
struct HeldFileContents: FileContentAccessing {
    let base: any FileContentAccessing
    let gate: ReadGate

    func readFile(at path: WorkspacePath, maxSize: Int64) async throws -> FileContents {
        await gate.wait()
        return try await base.readFile(at: path, maxSize: maxSize)
    }

    func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp {
        try await base.writeFile(data, to: path, precondition: precondition)
    }

    func stamp(at path: WorkspacePath) async throws -> FileStamp? {
        try await base.stamp(at: path)
    }

    func readSymbolicLink(at path: WorkspacePath) async throws -> Data? {
        try await base.readSymbolicLink(at: path)
    }
}
