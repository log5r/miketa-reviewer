import AgentKit
import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Synchronization
import Testing
import WorkspaceKit

/// セッションの一覧と再開（T69。AG-10、WS-05、M11。設計書 2.3）
@MainActor
final class AgentSessionListTests {
    typealias FakeProvider = AgentTestSupport.FakeProvider
    typealias FakeHosting = AgentTestSupport.FakeHosting

    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "AgentSessionListTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func closeAll() {
        for controller in controllers {
            controller.window?.close()
        }
    }

    private static func item(_ id: String, title: String?, date: Date? = Date(timeIntervalSince1970: 1_796_259_723), origin: AgentSessionListItem.Origin) -> AgentSessionListItem {
        AgentSessionListItem(reference: AgentSessionReference(provider: .claudeCode, id: AgentSessionID(id)), title: title, updatedAt: date, origin: origin)
    }

    // MARK: - 行

    @Test func rowsShowTheTitleDateAndOrigin() {
        let date = Date(timeIntervalSince1970: 1_796_259_723)
        let app = AgentSessionListRow(Self.item("a", title: "直して", date: date, origin: .app))
        #expect(app == AgentSessionListRow(
            title: "直して", date: date.formatted(date: .abbreviated, time: .shortened), origin: AgentStrings.sessionOriginApp
        ))
        let external = AgentSessionListRow(Self.item("b", title: nil, date: nil, origin: .external))
        #expect(external == AgentSessionListRow(title: AgentStrings.untitledSession, date: "—", origin: AgentStrings.sessionOriginExternal))
    }

    @Test func theCurrentSessionIsNotListed() {
        let items = [Self.item("a", title: "a", origin: .app), Self.item("b", title: "b", origin: .external)]
        let current = AgentSessionReference(provider: .claudeCode, id: "a")
        #expect(AgentSessionListRow.items(items, excluding: current).map(\.reference.id) == ["b"])
        #expect(AgentSessionListRow.items(items, excluding: nil).count == 2)
    }

    // MARK: - シート

    @Test func sheetSelectsTheFirstSessionAndResumesTheSelection() async {
        let items = [Self.item("a", title: "一つ目", origin: .app), Self.item("b", title: "二つ目", origin: .external)]
        let sheet = AgentSessionListSheet(current: nil) { items }
        _ = sheet.view
        await sheet.waitForLoad()
        #expect(sheet.tableView.numberOfRows == 2)
        #expect(sheet.tableView.selectedRow == 0)
        #expect(sheet.resumeButton.isEnabled)
        #expect(sheet.resumeButton.keyEquivalent == "\r")
        #expect(sheet.tableView.accessibilityIdentifier() == AgentSessionListSheet.tableAccessibilityIdentifier)
        let cell = sheet.tableView(sheet.tableView, viewFor: sheet.tableView.tableColumns[0], row: 1) as? NSTableCellView
        #expect(cell?.textField?.stringValue == "二つ目")

        sheet.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        var chosen: AgentSessionListItem??
        sheet.onFinish = { chosen = .some($0) }
        sheet.resume(nil)
        #expect(chosen == .some(items[1]))
    }

    /// ウィンドウのシートで「再開」を押すと、選んだセッションが返る（シートを閉じる処理が先に取りやめを返さない）。
    /// 取りやめと、ボタン以外で閉じたときは nil
    @Test func sheetInAWindowReturnsTheChosenSession() async throws {
        let items = [Self.item("a", title: "一つ目", origin: .app), Self.item("b", title: "二つ目", origin: .external)]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func present(_ action: @escaping @MainActor (AgentSessionListSheet, NSWindow) -> Void) async throws -> AgentSessionListItem? {
            let task = Task { await AgentSessionListSheet.run(in: window, current: nil) { items } }
            for _ in 0..<500 where window.attachedSheet == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let sheetWindow = try #require(window.attachedSheet)
            let sheet = try #require(sheetWindow.contentViewController as? AgentSessionListSheet)
            await sheet.waitForLoad()
            action(sheet, sheetWindow)
            let result = await task.value
            #expect(window.attachedSheet == nil)
            return result
        }

        let resumed = try await present { sheet, _ in
            sheet.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            sheet.resume(nil)
        }
        #expect(resumed == items[1])
        #expect(try await present { sheet, _ in sheet.cancel(nil) } == nil)
        #expect(try await present { _, sheetWindow in window.endSheet(sheetWindow) } == nil)
    }

    @Test func emptyListCannotBeResumed() async {
        let sheet = AgentSessionListSheet(current: AgentSessionReference(provider: .claudeCode, id: "a")) {
            [Self.item("a", title: "今の", origin: .app)]
        }
        _ = sheet.view
        await sheet.waitForLoad()
        #expect(sheet.tableView.numberOfRows == 0)
        #expect(!sheet.resumeButton.isEnabled)
        var chosen: AgentSessionListItem??
        sheet.onFinish = { chosen = .some($0) }
        sheet.resume(nil)
        #expect(chosen == nil)
        sheet.cancel(nil)
        #expect(chosen == .some(nil))
    }

    // MARK: - ウィンドウ

    private func makeWindowController(provider: FakeProvider?) throws -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: temporaryDirectory)
        let session = WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url))
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        let controller = WorkspaceWindowController(
            session: session, folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            agentHosting: FakeHosting(provider: provider)
        )
        controllers.append(controller)
        return controller
    }

    private func resumeItem() -> NSMenuItem {
        NSMenuItem(title: "", action: #selector(WorkspaceWindowController.resumeAgentSession(_:)), keyEquivalent: "")
    }

    /// 「セッションを再開…」はエージェントがあるときだけ有効。選んだアプリのセッションを開くと、以前の会話が出て、
    /// 送ると同じ ID で再開する
    @Test func resumingAnAppSessionShowsItsConversation() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        #expect(!controller.validateMenuItem(resumeItem()))
        await controller.prepare()
        #expect(controller.validateMenuItem(resumeItem()))
        let model = controller.agentPanel.model
        await model.waitForDetection()
        let area = try #require(controller.agentArea)

        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        #expect(await model.send("最初の話"))
        let first = try #require(provider.lastSession)
        first.emit(.messageChunk(ContentChunk(text: "前の答え", messageID: "m1")))
        first.emit(.turnEnded("turn-1", .endTurn))
        await AgentTestSupport.settle()
        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        #expect(area.session?.reference.id == "session-2")
        #expect(area.conversation.items.isEmpty)

        var listed: [AgentSessionListItem] = []
        var current: AgentSessionReference?
        controller.chooseAgentSession = { _, currentReference, load in
            current = currentReference
            listed = await load()
            return AgentSessionListRow.items(listed, excluding: currentReference).first { $0.reference.id == "session-1" }
        }
        controller.resumeAgentSession(nil)
        await controller.agentCommandTask?.value

        #expect(current?.id == "session-2")
        // 並びは更新日時の順（実時間なので、どちらが新しいかはターンの終わりの記録の時刻による）
        #expect(Set(listed.map(\.reference.id)) == ["session-1", "session-2"])
        #expect(listed.first { $0.reference.id == "session-1" }?.title == "最初の話")
        #expect(area.session == AgentAreaSession(reference: AgentSessionReference(provider: .claudeCode, id: "session-1"), status: .suspended))
        #expect(area.conversation.items.map(\.content).prefix(2) == [
            .userMessage("turn-1", [.text("最初の話")]), .agentMessage(text: "前の答え", messageID: "m1"),
        ])
        controller.agentPanel.update(area.conversation.items)
        #expect(controller.agentPanel.numberOfDisplayedRows >= 2)

        #expect(await model.send("続き"))
        #expect(provider.lastSession?.id == "session-1")
        #expect(provider.lastSession?.prompts == [[.text("続き")]])
        await controller.closeAgentArea()?.value
    }

    /// 外部のセッションは一覧に出て、開くと会話は空のまま、送ると同じ ID で再開する（M11）
    @Test func resumingAnExternalSession() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        provider.external.withLock {
            $0 = [AgentSessionSummary(id: "outside", provider: .claudeCode, title: "ターミナルの話\n2 行目", updatedAt: Date())]
        }
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        let model = controller.agentPanel.model
        await model.waitForDetection()
        var listed: [AgentSessionListItem] = []
        controller.chooseAgentSession = { _, _, load in
            listed = await load()
            return listed.first
        }
        controller.resumeAgentSession(nil)
        await controller.agentCommandTask?.value

        #expect(listed.map(\.title) == ["ターミナルの話"])
        #expect(listed.map(\.origin) == [.external])
        let area = try #require(controller.agentArea)
        #expect(area.session?.reference.id == "outside")
        #expect(area.conversation.items.isEmpty)
        #expect(await model.send("続けて"))
        #expect(provider.lastSession?.id == "outside")
        await controller.closeAgentArea()?.value
    }

    /// インスペクタを畳んでいて CLI をまだ探していなくても、探し終えてから選んだセッションを開く
    @Test func resumingWithACollapsedInspectorWaitsForDetection() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        provider.external.withLock {
            $0 = [AgentSessionSummary(id: "outside", provider: .claudeCode, title: "外", updatedAt: Date())]
        }
        let (released, release) = AsyncStream<Void>.makeStream()
        provider.beforeDetect.withLock { $0 = { for await _ in released { return } } }
        let controller = try makeWindowController(provider: provider)
        try #require(controller.splitViewController.inspectorItem).isCollapsed = true
        await controller.prepare()
        #expect(provider.detectCount.withLock { $0 } == 0)
        controller.chooseAgentSession = { _, _, load in
            let items = await load()
            release.finish()
            return items.first
        }
        controller.resumeAgentSession(nil)
        await controller.agentCommandTask?.value
        #expect(provider.detectCount.withLock { $0 } == 1)
        #expect(controller.agentArea?.session?.reference.id == "outside")
        await controller.closeAgentArea()?.value
    }

    /// 取りやめたら何も変えない
    @Test func cancellingTheListKeepsTheCurrentSession() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        controller.chooseAgentSession = { _, _, _ in nil }
        controller.resumeAgentSession(nil)
        await controller.agentCommandTask?.value
        #expect(controller.agentArea?.session?.reference.id == "session-1")
        #expect(provider.lastSession?.isClosed == false)
        await controller.closeAgentArea()?.value
    }
}
