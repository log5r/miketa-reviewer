import AgentKit
import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Synchronization
import Testing
import WorkspaceKit

/// 権限要求の編集の提案の行、提案のタブ、編集して承認（設計書 2.3、2.5。AG-07、計画 3 の M10。T68）
@MainActor
final class AgentEditProposalTests {
    typealias FakeProvider = AgentTestSupport.FakeProvider
    typealias FakeHosting = AgentTestSupport.FakeHosting

    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "AgentEditProposalTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory.appending(path: "Sources"), withIntermediateDirectories: true)
        try Data("one\ntwo\nthree\n".utf8).write(to: temporaryDirectory.appending(path: "Sources/a.swift"))
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func closeAll() {
        for controller in controllers {
            controller.close()
        }
        controllers.removeAll()
    }

    private func startedController() async throws -> (WorkspaceWindowController, AgentTestSupport.FakeSession) {
        let provider = FakeProvider()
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
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        let agentSession = try #require(provider.lastSession)
        await AgentTestSupport.settle()
        return (controller, agentSession)
    }

    private func filePath(_ relative: String) -> String {
        temporaryDirectory.appending(path: relative).path(percentEncoded: false)
    }

    private static func request(_ id: String, _ edit: FileEdit) -> PermissionRequest {
        let name = if case .write = edit { "Write" } else { "Edit" }
        return PermissionRequest(
            id: PermissionRequestID(id),
            toolCall: ToolCall(
                id: ToolCallID(id), name: name, kind: .edit, title: edit.path,
                locations: [ToolCallLocation(path: edit.path)], content: [.edit(edit)]
            ),
            options: [.allowOnce, .rejectOnce]
        )
    }

    // MARK: - 行

    /// 待っている提案の行は、ファイル名と行数、「差分を表示」を出す。応えた後はボタンを消し、要約は残す
    @Test func proposalRowsShowTheSummaryAndShowDiff() {
        let request = Self.request("perm-1", .write(path: "/r/a.swift", content: "x"))
        let info = ChatRowPresentation.ProposalInfo(name: "a.swift", summary: EditProposalSummary(addedLines: 2, removedLines: 1))
        let pending = ChatRowPresentation.content(for: .permissionRequest(request, .pending), proposal: info)
        #expect(pending.showsProposalDiff)
        #expect(pending.text.string.components(separatedBy: "\n").dropFirst().first == "a.swift  +2 −1")
        let computing = ChatRowPresentation.content(
            for: .permissionRequest(request, .pending), proposal: ChatRowPresentation.ProposalInfo(name: "a.swift", summary: nil)
        )
        #expect(computing.text.string.components(separatedBy: "\n").dropFirst().first == "a.swift")
        let answered = ChatRowPresentation.content(for: .permissionRequest(request, .decided(.allowOnce)), proposal: info)
        #expect(!answered.showsProposalDiff)
        #expect(answered.text.string.contains("a.swift  +2 −1"))
        #expect(!ChatRowPresentation.content(for: .permissionRequest(request, .pending)).showsProposalDiff)

        let cell = ChatRowCellView()
        var shown = 0
        cell.onShowProposalDiff = { shown += 1 }
        cell.configure(pending)
        let button = try? #require(cell.showProposalDiffButton)
        #expect(button?.title == AgentStrings.showDiff)
        #expect(cell.choiceStack.arrangedSubviews.first === button)
        #expect(cell.choiceButtons.map(\.title) == [AgentStrings.allowOnce, AgentStrings.deny])
        button?.performClick(nil)
        #expect(shown == 1)
        cell.configure(answered)
        #expect(cell.choiceStack.isHidden)
        #expect(cell.showProposalDiffButton == nil)
    }

    /// 提案のタブの読み上げと識別子、置換の前後だけを比べたときの注記と、読めなかったときの案内
    @Test func proposalTabPresentation() {
        let item = EditorTabBarItem(id: ObjectIdentifier(NSObject.self), name: "a.swift", relativePath: "Sources/a.swift", isPreview: false, isDiff: true, isProposal: true)
        let view = EditorTabItemView(item: item, icon: NSImage())
        #expect(view.accessibilityLabel() == DiffTabPresentation.proposalTabAccessibilityLabel(name: "a.swift"))
        #expect(view.accessibilityIdentifier() == "editor-proposal-tab:Sources/a.swift")
        #expect(!DiffTabPresentation.text(of: .proposalFragment).isEmpty)
        guard case .notice(let notice) = DiffTabPresentation.display(of: .failed(CocoaError(.fileReadNoPermission)), title: "a", kind: .proposal) else {
            Issue.record("案内にならない")
            return
        }
        #expect(notice.message == DiffTabPresentation.proposalFailureMessage)
    }

    // MARK: - タブ

    /// 行の要約を計算し、「差分を表示」で提案のタブを開く。タブの「承認」で CLI に応え、要求が片付くとタブを閉じる
    @Test func approvingFromTheProposalTab() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController()
        let panel = controller.agentPanel
        let documents = controller.session.documents
        #expect(await panel.model.send("Fix it"))
        let edit = FileEdit.replace(path: filePath("Sources/a.swift"), oldString: "two", newString: "TWO", replaceAll: false)
        session.emit(.permissionRequest(Self.request("perm-1", edit)))
        await AgentTestSupport.settle()
        await panel.model.waitForProposalSummaries()
        await AgentTestSupport.settle()

        let items = try #require(controller.agentArea?.conversation.items)
        let index = try #require(items.lastIndex { if case .permissionRequest = $0.content { true } else { false } })
        #expect(panel.model.proposalSummaries[PermissionRequestID("perm-1")] == EditProposalSummary(addedLines: 1, removedLines: 1))
        #expect(panel.presentation(at: index).showsProposalDiff)
        #expect(panel.presentation(at: index).text.string.contains("a.swift  +1 −1"))

        panel.showProposal(forItemWithID: items[index].id)
        let tab = try #require(documents.selected)
        #expect(tab.kind == .proposal)
        #expect(tab.proposal?.requestID == PermissionRequestID("perm-1"))
        await documents.waitForPendingDiskComparisons()
        guard case .text(let diff)? = tab.diff?.loadedContent?.body else {
            Issue.record("提案の差分にならない: \(String(describing: tab.diff?.content))")
            return
        }
        #expect(diff.newLines == ["one", "TWO", "three"])
        #expect(controller.selectedEditProposal?.requestID == PermissionRequestID("perm-1"))
        // 比較対象のポップアップの代わりに見出しと、編集して承認、拒否、承認のボタンを出す
        let tabController = try #require(controller.editorTabs.selectedDiffTabViewController)
        #expect(tabController.proposalTitleField.superview != nil)
        #expect(tabController.comparisonPopUp.superview == nil)
        #expect(tabController.approveProposalButton.superview != nil)
        #expect(tabController.approveProposalButton.action == #selector(WorkspaceWindowController.approveEditProposal(_:)))
        #expect(tabController.denyProposalButton.action == #selector(WorkspaceWindowController.denyEditProposal(_:)))
        #expect(tabController.editAndApproveButton.action == #selector(WorkspaceWindowController.reviseEditProposal(_:)))
        #expect(tabController.notesStack.arrangedSubviews.isEmpty)

        controller.approveEditProposal(nil)
        await panel.respondTask?.value
        await AgentTestSupport.settle()
        #expect(session.responses.withLock { $0 } == [.allowOnce])
        #expect(tab.isClosed)
        #expect(documents.proposalDocument(for: PermissionRequestID("perm-1")) == nil)
        await controller.closeAgentArea()?.value
    }

    /// 「編集して承認…」は直した内容で承認する（Write は全文）。取りやめたら送らない。タブの「拒否…」は理由を尋ねる
    @Test func revisingAndDenyingFromTheProposalTab() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController()
        let panel = controller.agentPanel
        let documents = controller.session.documents
        #expect(await panel.model.send("Write it"))
        let path = filePath("Sources/b.swift")
        session.emit(.permissionRequest(Self.request("perm-1", .write(path: path, content: "proposed\n"))))
        await AgentTestSupport.settle()
        let proposal = try #require(panel.model.pendingPermissionRequest.flatMap(panel.model.proposal(for:)))
        documents.openProposal(proposal)
        // タブの画面ができるまで待つ（ボタンは選択中の提案のタブに応える）
        await AgentTestSupport.settle()

        var asked: [String] = []
        panel.asksRevisedText = { proposal in
            asked.append(proposal.revisableText)
            return nil
        }
        controller.reviseEditProposal(nil)
        await panel.respondTask?.value
        #expect(asked == ["proposed\n"])
        #expect(session.responses.withLock { $0.isEmpty })

        panel.asksRevisedText = { _ in "revised\n" }
        controller.reviseEditProposal(nil)
        await panel.respondTask?.value
        await AgentTestSupport.settle()
        #expect(session.responses.withLock { $0 } == [.allow(always: false, revisedEdit: .write(path: path, content: "revised\n"))])
        #expect(documents.documents.allSatisfy { $0.kind != .proposal })

        // 直さずに承認したら、直した内容は付けない
        session.emit(.permissionRequest(Self.request("perm-2", .write(path: path, content: "again\n"))))
        await AgentTestSupport.settle()
        let second = try #require(panel.model.pendingPermissionRequest.flatMap(panel.model.proposal(for:)))
        documents.openProposal(second)
        await AgentTestSupport.settle()
        panel.asksRevisedText = { $0.revisableText }
        controller.reviseEditProposal(nil)
        await panel.respondTask?.value
        await AgentTestSupport.settle()
        #expect(session.responses.withLock { $0.last } == .allowOnce)

        session.emit(.permissionRequest(Self.request("perm-3", .write(path: path, content: "third\n"))))
        await AgentTestSupport.settle()
        let third = try #require(panel.model.pendingPermissionRequest.flatMap(panel.model.proposal(for:)))
        documents.openProposal(third)
        await AgentTestSupport.settle()
        panel.asksDenyReason = { "Keep the old file" }
        controller.denyEditProposal(nil)
        await panel.respondTask?.value
        await AgentTestSupport.settle()
        #expect(session.responses.withLock { $0.last } == .reject(always: false, reason: "Keep the old file"))
        await controller.closeAgentArea()?.value
    }

    /// CLI が要求を取り下げたら、提案のタブを閉じる。ワークスペースの外の提案は行に要約もボタンも出さない
    @Test func withdrawnOrOutsideProposals() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController()
        let panel = controller.agentPanel
        let documents = controller.session.documents
        #expect(await panel.model.send("Edit"))
        session.emit(.permissionRequest(Self.request("perm-1", .write(path: filePath("Sources/a.swift"), content: "x\n"))))
        await AgentTestSupport.settle()
        let proposal = try #require(panel.model.pendingPermissionRequest.flatMap(panel.model.proposal(for:)))
        let tab = documents.openProposal(proposal)
        session.emit(.permissionRequestResolved(PermissionRequestID("perm-1")))
        await AgentTestSupport.settle()
        #expect(tab.isClosed)

        let outside = Self.request("perm-2", .write(path: "/etc/hosts", content: "x"))
        session.emit(.permissionRequest(outside))
        await AgentTestSupport.settle()
        #expect(panel.model.proposal(for: outside) == nil)
        let index = try #require(controller.agentArea?.conversation.items.indices.last)
        #expect(!panel.presentation(at: index).showsProposalDiff)
        await controller.closeAgentArea()?.value
    }

    /// CLI が終わったら、応答を待っていた提案のタブを閉じ、承認できなくする
    @Test func endedSessionClosesItsProposals() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController()
        let panel = controller.agentPanel
        let documents = controller.session.documents
        #expect(await panel.model.send("Edit"))
        session.emit(.permissionRequest(Self.request("perm-1", .write(path: filePath("Sources/a.swift"), content: "x\n"))))
        await AgentTestSupport.settle()
        let proposal = try #require(panel.model.pendingPermissionRequest.flatMap(panel.model.proposal(for:)))
        let tab = documents.openProposal(proposal)
        await AgentTestSupport.settle()
        #expect(controller.selectedEditProposal != nil)

        session.emit(.terminated(AgentTermination(reason: .exited(1))))
        await AgentTestSupport.settle()
        #expect(tab.isClosed)
        #expect(panel.model.pendingPermissionRequest == nil)
        #expect(panel.model.pendingPermissionRequest(withID: PermissionRequestID("perm-1")) == nil)
        let index = try #require(controller.agentArea?.conversation.items.firstIndex { if case .permissionRequest = $0.content { true } else { false } })
        #expect(panel.presentation(at: index).permissionChoices.isEmpty)
        #expect(!panel.presentation(at: index).showsProposalDiff)
        await controller.closeAgentArea()?.value
    }

    /// ウィンドウのシートで「承認」を押すと、書いた内容が返る（シートを閉じる処理が先に取りやめを返さない）。
    /// 「キャンセル」とボタン以外で閉じたときは nil
    @Test func revisedEditSheetInAWindowReturnsTheText() async throws {
        let proposal = EditProposal(
            requestID: PermissionRequestID("perm-1"), path: try #require(WorkspacePath("a.txt")),
            edit: .write(path: filePath("a.txt"), content: "proposed\n")
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func present(_ action: @escaping @MainActor (RevisedEditSheet, NSWindow) -> Void) async throws -> String? {
            let task = Task { await RevisedEditSheet.run(for: proposal, in: window) }
            for _ in 0..<500 where window.attachedSheet == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let sheetWindow = try #require(window.attachedSheet)
            let sheet = try #require(sheetWindow.contentViewController as? RevisedEditSheet)
            action(sheet, sheetWindow)
            let result = await task.value
            #expect(window.attachedSheet == nil)
            return result
        }

        let approved = try await present { sheet, _ in
            sheet.textView.string = "revised\n"
            sheet.approve(nil)
        }
        #expect(approved == "revised\n")
        #expect(try await present { sheet, _ in sheet.cancel(nil) } == nil)
        #expect(try await present { _, sheetWindow in window.endSheet(sheetWindow) } == nil)
    }
}
