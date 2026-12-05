import AgentKit
import AppKit
import DiffCore
import Foundation
import LocalHost
@testable import MiketaReviewer
import Synchronization
import Testing
import WorkspaceKit

/// インスペクタの対話パネル（T64。AG-01、AG-02、WS-05、WS-07、設計書 2.3）
@MainActor
final class AgentPanelTests {
    typealias FakeProvider = AgentTestSupport.FakeProvider
    typealias FakeHosting = AgentTestSupport.FakeHosting

    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "AgentPanelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    // MARK: - 状態ごとの表示

    private static func state(
        hasAgent: Bool = true,
        isTrusted: Bool = true,
        isRepository: Bool? = true,
        detection: AgentPanelState.Detection = .detected(FakeProvider.usable),
        session: AgentAreaSession? = nil,
        isStarting: Bool = false,
        isTurnActive: Bool = false,
        hasConversation: Bool = false,
        failure: String? = nil
    ) -> AgentPanelState {
        AgentPanelState(
            hasAgent: hasAgent, isTrusted: isTrusted, isRepository: isRepository, detection: detection, session: session,
            isStarting: isStarting, isTurnActive: isTurnActive, hasConversation: hasConversation, failure: failure
        )
    }

    private static func detection(
        executable: URL? = URL(filePath: "/usr/local/bin/claude"),
        version: AgentVersion? = AgentVersion([2, 1, 337]),
        compatibility: AgentDetection.Compatibility = .verified,
        login: AgentDetection.LoginState = .loggedIn,
        locateFailure: AgentDetection.LocateFailure? = nil
    ) -> AgentPanelState.Detection {
        .detected(AgentDetection(
            provider: .claudeCode, executable: executable, source: .path, version: version,
            compatibility: compatibility, login: login, locateFailure: locateFailure
        ))
    }

    @Test func readyStateCanStartAndSend() {
        let state = Self.state()
        #expect(state.banner == nil)
        #expect(state.canSend)
        #expect(state.canStartSession)
        #expect(state.showsEmptyState)
        #expect(!state.showsNotRepositoryNotice)
    }

    /// 制限モード（WS-07）は説明と信頼済みへの切り替えを出し、送れない
    @Test func restrictedModeOffersToTrustTheFolder() {
        let state = Self.state(isTrusted: false)
        #expect(state.banner == .restricted)
        #expect(state.banner?.action == .trustFolder)
        #expect(!state.canSend)
        #expect(!state.canStartSession)
        let content = AgentPanelBannerPresentation.content(.restricted)
        #expect(content.title == AgentStrings.restrictedTitle)
        #expect(content.actionTitle == AgentStrings.trustFolder)
    }

    @Test func unavailableAndDetectingStates() {
        #expect(Self.state(hasAgent: false).banner == .unavailable)
        #expect(Self.state(hasAgent: false).banner?.action == nil)
        let detecting = Self.state(detection: .detecting)
        #expect(detecting.banner == .detecting)
        #expect(!detecting.canSend)
        #expect(AgentPanelBannerPresentation.content(.detecting).showsProgress)
        #expect(Self.state(detection: .notStarted).banner == .detecting)
    }

    /// CLI が見つからない、ログインしていないなど（T60 の理由）は、理由と対処（もう一度確認）を出す
    @Test func detectionProblemsShowTheReasonAndAction() throws {
        let notFound = Self.state(detection: Self.detection(executable: nil, version: nil, compatibility: .unknown, login: .unknown))
        #expect(notFound.banner == .problem(.notFound))
        #expect(notFound.banner?.action == .checkAgain)
        #expect(!notFound.canSend)

        let loggedOut = Self.state(detection: Self.detection(login: .notLoggedIn))
        #expect(loggedOut.banner == .problem(.notLoggedIn))
        #expect(AgentPanelBannerPresentation.content(.problem(.notLoggedIn)).title == AgentStrings.notLoggedInTitle)

        let tooOld = AgentDetection.Problem.tooOld(installed: AgentVersion([2, 0, 1]), minimum: AgentVersion([2, 1, 337]))
        let tooOldContent = AgentPanelBannerPresentation.content(.problem(tooOld))
        #expect(tooOldContent.message.contains("2.0.1"))
        #expect(tooOldContent.message.contains("2.1.337"))
        #expect(tooOldContent.actionTitle == AgentStrings.checkAgain)

        let path = URL(filePath: "/opt/claude")
        let invalid = AgentPanelBannerPresentation.content(.problem(.invalidOverride(.overrideNotFound(path))))
        #expect(invalid.message.contains("/opt/claude"))
    }

    /// 検証済みより新しい版は、警告を出して使う（AG-22）
    @Test func newerVersionWarnsButStillWorks() {
        let state = Self.state(detection: Self.detection(
            version: AgentVersion([3, 0]), compatibility: .newerThanVerified(verifiedUpTo: AgentVersion([2, 1, 337]))
        ))
        #expect(state.banner == .newerThanVerified(installed: AgentVersion([3, 0]), verified: AgentVersion([2, 1, 337])))
        #expect(state.canSend)
    }

    /// Git リポジトリでなければ、ターンの変更を記録できないことを知らせる。分からない間は出さない
    @Test func notRepositoryNotice() {
        #expect(Self.state(isRepository: false).showsNotRepositoryNotice)
        #expect(!Self.state(isRepository: nil).showsNotRepositoryNotice)
        #expect(!Self.state(isTrusted: false, isRepository: false).showsNotRepositoryNotice)
    }

    @Test func busyStatesBlockSending() {
        let reference = AgentSessionReference(provider: .claudeCode, id: "s1")
        let starting = Self.state(isStarting: true)
        #expect(starting.banner == .progress(AgentStrings.starting))
        #expect(!starting.canSend)
        #expect(!starting.canStartSession)
        let resuming = Self.state(session: AgentAreaSession(reference: reference, status: .resuming))
        #expect(resuming.banner == .progress(AgentStrings.resuming))
        let turn = Self.state(session: AgentAreaSession(reference: reference, status: .running), isTurnActive: true)
        #expect(turn.isBusy)
        #expect(!turn.canSend)
        #expect(turn.canStartSession)
        #expect(!turn.showsEmptyState)
        #expect(Self.state(failure: "boom").banner == .failure("boom"))
    }

    /// 送れなかった本文は入力欄に戻す。送っている間に書いた下書きは消さず、空行を挟んで後に続ける
    @Test func failedMessageIsRestoredBeforeTheNewDraft() {
        #expect(AgentPanelViewController.restoredDraft(failed: "Fix it", current: "") == "Fix it")
        #expect(AgentPanelViewController.restoredDraft(failed: "Fix it", current: "Next") == "Fix it\n\nNext")
    }

    // MARK: - 会話の行

    private func makePanel() -> AgentPanelViewController {
        let model = AgentPanelModel(area: nil, hosting: nil, isTrusted: { true }, isRepository: { true })
        let panel = AgentPanelViewController(model: model)
        panel.view.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        panel.view.layoutSubtreeIfNeeded()
        return panel
    }

    private static func agent(_ id: Int, _ text: String) -> ConversationItem {
        ConversationItem(id: id, content: .agentMessage(text: text, messageID: "m\(id)"))
    }

    /// ストリーミング中は、最後の行だけを作り直す。増えた行は足し、並びが変わったら全体を読み直す
    @Test func streamingRebuildsOnlyTheLastRow() {
        let panel = makePanel()
        let user = ConversationItem(id: 0, content: .userMessage("turn-1", [.text("Fix it")]))
        panel.update([user, Self.agent(1, "Hel")])
        #expect(panel.numberOfDisplayedRows == 2)
        #expect(panel.tableView.numberOfRows == 2)

        panel.update([user, Self.agent(1, "Hello, **wor")])
        #expect(panel.lastRebuiltRows == IndexSet(integer: 1))
        #expect(panel.rowText(at: 1).string == "Hello, **wor")

        panel.update([user, Self.agent(1, "Hello, **world**")])
        #expect(panel.lastRebuiltRows == IndexSet(integer: 1))
        #expect(panel.rowText(at: 1).string == "Hello, world")

        panel.update([user, Self.agent(1, "Hello, **world**"), Self.agent(2, "Next")])
        #expect(panel.lastRebuiltRows == IndexSet(integer: 2))
        #expect(panel.tableView.numberOfRows == 3)

        // 作り直した会話（新しいセッション）は全体を読み直す
        panel.update([Self.agent(0, "Fresh")])
        #expect(panel.lastRebuiltRows == IndexSet(integer: 0))
        #expect(panel.tableView.numberOfRows == 1)
        #expect(panel.rowText(at: 0).string == "Fresh")
    }

    /// 本文が長くなると行が高くなる。作り直した行の高さを知らせる
    @Test func rowHeightFollowsTheText() {
        let panel = makePanel()
        panel.update([Self.agent(0, "Short")])
        let short = panel.tableView.rect(ofRow: 0).height
        panel.update([Self.agent(0, String(repeating: "A long line that wraps. ", count: 40))])
        #expect(panel.tableView.rect(ofRow: 0).height > short * 3)
    }

    @Test func rowPresentationPerKind() {
        let user = ChatRowPresentation.content(for: .userMessage("t", [.text("Hi"), .reference(FileReference(path: "a.swift", lines: 2...4))]))
        #expect(user.style == .user)
        #expect(user.text.string == "Hi @a.swift#L2-4")
        let typed = ChatRowPresentation.userText([.text("Look at "), .reference(FileReference(path: "My Docs", isDirectory: true)), .text("\nplease")])
        #expect(typed == "Look at @\"My Docs/\"\nplease")

        let failed = ChatRowPresentation.content(for: .notice(.turnFailed("t", message: "API error")))
        #expect(failed.style == .notice)
        #expect(failed.text.string == AgentStrings.turnFailed(message: "API error"))

        let tool = ChatRowPresentation.content(for: .toolCall(ToolCall(id: "1", name: "Read", kind: .read, title: "a.swift")))
        #expect(tool.style == .secondary)
        #expect(tool.text.string == AgentStrings.toolSummary(.read, name: "Read", subject: "a.swift") + "…")
    }

    // MARK: - ウィンドウ

    private func makeWindowController(
        provider: FakeProvider?,
        trust: WorkspaceTrustPolicy = .assumeTrusted,
        prompter: any UnsavedChangesPrompting = UnsavedChangesAlert()
    ) throws -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: temporaryDirectory)
        let session = WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url))
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        let controller = WorkspaceWindowController(
            session: session, folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: trust,
            settings: EditorTestSupport.makeSettings(),
            unsavedChangesPrompter: prompter,
            agentHosting: FakeHosting(provider: provider)
        )
        controllers.append(controller)
        return controller
    }

    private func newSessionItem() -> NSMenuItem {
        NSMenuItem(title: "", action: #selector(WorkspaceWindowController.startNewAgentSession(_:)), keyEquivalent: "")
    }

    /// エージェント > 新しいセッション は、信頼済みでエージェントがあるときだけ有効
    @Test func newSessionCommandIsValidatedByTrustAndAgent() async throws {
        defer { closeAll() }
        let controller = try makeWindowController(provider: FakeProvider())
        #expect(!controller.validateMenuItem(newSessionItem()))  // 信頼をまだ読んでいない
        await controller.prepare()
        #expect(controller.validateMenuItem(newSessionItem()))

        let withoutAgent = try makeWindowController(provider: nil)
        await withoutAgent.prepare()
        #expect(!withoutAgent.validateMenuItem(newSessionItem()))
        #expect(withoutAgent.agentPanel.model.state.banner == .unavailable)
    }

    /// 「エージェント」のメニューの項目は、どれもウィンドウが有効・無効を決める（T77）。エージェントのないウィンドウでは、
    /// どの項目も無効になる（既定の「有効」に落ちない）
    @Test func everyAgentMenuItemIsValidatedByTheWindow() async throws {
        defer { closeAll() }
        let agentMenu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[5].submenu)
        let items = agentMenu.items.filter { !$0.isSeparatorItem }
        #expect(items.count == 8)
        let withoutAgent = try makeWindowController(provider: nil)
        await withoutAgent.prepare()
        for item in items {
            #expect(!withoutAgent.validateMenuItem(item), "\(item.title)")
        }
    }

    /// 開いたら CLI を探し、新しいセッションを始めて送ると、応答がパネルに出る。セッションの ID をウィンドウの状態に写す
    @Test func startingASessionAndSendingShowsTheReply() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        let model = controller.agentPanel.model
        await model.waitForDetection()
        #expect(provider.detectCount.withLock { $0 } == 1)
        #expect(model.state.banner == nil)

        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        let session = try #require(provider.lastSession)
        let area = try #require(controller.agentArea)
        #expect(area.session?.reference == AgentSessionReference(provider: .claudeCode, id: "session-1"))

        #expect(await model.send("Hello"))
        #expect(session.prompts == [[.text("Hello")]])
        session.emit(.messageChunk(ContentChunk(text: "Hi **there**", messageID: "m1")))
        await AgentTestSupport.settle()
        controller.agentPanel.update(area.conversation.items)
        #expect(controller.agentPanel.numberOfDisplayedRows == 2)
        #expect(controller.agentPanel.rowText(at: 1).string == "Hi there")

        await controller.waitForSubscribedState { _ in true }
        await AgentTestSupport.settle()
        #expect(controller.stateKeeper.windowState.agent.session?.id == "session-1")
        session.emit(.turnEnded("turn-1", .endTurn))
        await AgentTestSupport.settle()
        await controller.closeAgentArea()?.value
        #expect(session.isClosed)
    }

    /// CLI を探している間に新しいセッションのコマンドを取り消したら（ウィンドウを閉じたら）、探し終えても始めない
    @Test func cancellingTheNewSessionCommandDuringDetectionDoesNotStart() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let (released, release) = AsyncStream<Void>.makeStream()
        provider.beforeDetect.withLock { $0 = { for await _ in released { return } } }
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        #expect(controller.agentPanel.model.detection == .detecting)

        controller.startNewAgentSession(nil)
        let command = try #require(controller.agentCommandTask)
        command.cancel()
        release.yield()
        await command.value
        await controller.agentPanel.model.waitForDetection()
        #expect(provider.lastSession == nil)
        #expect(controller.agentArea?.session == nil)
    }

    /// ターン中だけ停止でき、停止は CLI に中断を送る（AG-03。T66）。送信中は送るボタンの代わりに停止のボタンを出す
    @Test func stoppingATurnInterruptsTheSession() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        let model = controller.agentPanel.model
        await model.waitForDetection()
        let stopItem = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.stopAgentTurn(_:)), keyEquivalent: "")
        #expect(!model.state.canStop)
        #expect(!controller.validateMenuItem(stopItem))

        #expect(await model.send("Hello"))
        let session = try #require(provider.lastSession)
        #expect(model.state.canStop)
        #expect(controller.validateMenuItem(stopItem))
        controller.agentPanel.apply(model.state)
        #expect(!controller.agentPanel.stopButton.isHidden)
        #expect(controller.agentPanel.sendButton.isHidden)

        controller.stopAgentTurn(nil)
        await controller.agentPanel.stopTask?.value
        #expect(session.interruptCount.withLock { $0 } == 1)
        session.emit(.turnEnded("turn-1", .cancelled))
        await AgentTestSupport.settle()
        #expect(!model.state.canStop)
        await controller.closeAgentArea()?.value
    }

    /// 入力欄のメンションは、送るときにワークスペースのファイルの参照になる（AG-05。T66）
    @Test func sendingConvertsMentionsToReferences() async throws {
        defer { closeAll() }
        try Data("let a = 1\n".utf8).write(to: temporaryDirectory.appending(path: "a.swift"))
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        controller.agentPanel.inputView.string = "Explain @a.swift#L1 and @missing.swift"
        controller.agentPanel.sendMessage(nil)
        await controller.agentPanel.sendTask?.value
        let session = try #require(provider.lastSession)
        #expect(session.prompts == [[
            .text("Explain "), .reference(FileReference(path: "a.swift", lines: 1...1)), .text(" and @missing.swift"),
        ]])
        #expect(controller.agentPanel.inputView.string.isEmpty)
        session.emit(.turnEnded("turn-1", .endTurn))
        await AgentTestSupport.settle()
        await controller.closeAgentArea()?.value
    }

    /// 選択範囲の添付は、エディタの選択した行の参照を入力欄に入れる（AG-05。T66）
    @Test func addSelectionInsertsTheEditorLines() async throws {
        defer { closeAll() }
        try Data("one\ntwo\nthree\n".utf8).write(to: temporaryDirectory.appending(path: "a.swift"))
        let controller = try makeWindowController(provider: FakeProvider())
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        let addItem = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.addSelectionToAgent(_:)), keyEquivalent: "")
        #expect(!controller.validateMenuItem(addItem))  // タブがない

        _ = controller.window?.contentView
        let document = controller.session.documents.open(WorkspacePath("a.swift")!, presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        let textView = try #require(controller.selectedEditorTextView)
        textView.setSelectedRange(NSRange(location: 4, length: 6))
        #expect(controller.validateMenuItem(addItem))
        controller.addSelectionToAgent(nil)
        #expect(controller.agentPanel.inputView.string == "@a.swift#L2-3 ")
    }

    // MARK: - 設定（T75。SET-02、SET-06、AG-08、ED-08）

    /// 開始は設定の既定の権限モードで CLI を起動する。送る前の保存を切ると、未保存の文書があれば送る前に尋ね、
    /// キャンセルなら送らず、保存せずに送るなら保存しないで送る
    @Test func agentSettingsReachTheSession() async throws {
        defer { closeAll() }
        try Data("let a = 1\n".utf8).write(to: temporaryDirectory.appending(path: "a.swift"))
        let prompter = FakeUnsavedChangesPrompter()
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider, prompter: prompter)
        await controller.prepare()
        let model = controller.agentPanel.model
        await model.waitForDetection()
        controller.settings.agentDefaultMode = .plan
        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        #expect(provider.configs.withLock { $0.map(\.mode) } == ["plan"])
        let session = try #require(provider.lastSession)

        _ = controller.window?.contentView
        let document = controller.session.documents.open(WorkspacePath("a.swift")!, presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        let textView = try #require(controller.selectedEditorTextView)
        textView.insertText("// x\n", replacementRange: NSRange(location: 0, length: 0))
        #expect(!controller.session.documents.unsavedDocumentPaths.isEmpty)

        controller.settings.autosavesBeforeAgentMessage = false
        prompter.sendAnswers = [.cancel, .sendWithoutSaving]
        #expect(await !model.send("Hello"))
        #expect(prompter.events == [.sendWithUnsaved(["a.swift"])])
        #expect(session.prompts.isEmpty)

        #expect(await model.send("Hello"))
        #expect(prompter.events.count == 2)
        #expect(session.prompts.count == 1)
        #expect(!controller.session.documents.unsavedDocumentPaths.isEmpty)
        await controller.closeAgentArea()?.value
    }

    // MARK: - レビューコメント（T72。RV-02、M13、M14）

    /// エディタを開き、選択を置いた画面を返す
    private func openEditor(
        _ controller: WorkspaceWindowController, path: String, selection: NSRange
    ) async throws -> DocumentViewController {
        _ = controller.window?.contentView
        let document = controller.session.documents.open(WorkspacePath(path)!, presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        documentController.view.layoutSubtreeIfNeeded()
        try #require(controller.selectedEditorTextView).setSelectedRange(selection)
        return documentController
    }

    /// エディタの選択の行にコメントを付けると、ガターに印が出て、下書きに入る（抜粋はバッファの行）
    @Test func editorCommentsAreAddedFromTheMenu() async throws {
        defer { closeAll() }
        try Data("one\ntwo\nthree\n".utf8).write(to: temporaryDirectory.appending(path: "a.swift"))
        let controller = try makeWindowController(provider: FakeProvider())
        await controller.prepare()
        let addItem = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.addReviewComment(_:)), keyEquivalent: "")
        #expect(!controller.validateMenuItem(addItem))  // タブがない

        let editor = try await openEditor(controller, path: "a.swift", selection: NSRange(location: 4, length: 9))
        #expect(controller.validateMenuItem(addItem))
        controller.addReviewComment(nil)
        let popover = try #require(editor.commentPopoverController)
        #expect(editor.commentPopoverLine == 2)
        let cell = try #require(popover.cells[DiffCommentItem.composerID])
        #expect(cell.isEditing)
        cell.textView.string = "Merge these lines."
        cell.textDidChange(Notification(name: NSText.didChangeNotification, object: cell.textView))
        popover.save(DiffCommentItem.composerID)

        let draft = try #require(controller.session.reviewComments.drafts.first)
        #expect(draft.source == .editor(WorkspacePath("a.swift")!))
        #expect(draft.side == .new)
        #expect(draft.lines == 1...2)
        #expect(draft.excerpt == ["two", "three"])
        #expect(draft.body == "Merge these lines.")
        #expect(editor.commentPopoverController == nil)
        #expect(editor.editor?.gutter.commentLines == [2])
        let gutter = try #require(editor.editor?.gutter)
        let mark = try #require(gutter.commentRect(forLine: 2))
        #expect(mark.maxX <= LineNumberGutter.commentColumnWidth)
        #expect(gutter.commentLine(at: NSPoint(x: mark.midX, y: mark.midY))?.line == 2)
        #expect(gutter.commentLine(at: NSPoint(x: gutter.bounds.width - 2, y: mark.midY)) == nil)

        // 下書きの一覧の「開く」は、その行のポップオーバーを出す（出せるようになるまで待つ）
        controller.openReviewComment(draft.id)
        #expect(editor.commentPopoverLine == 2 || editor.pendingCommentReveal == draft.id)
        editor.closeCommentPopover()
        editor.pendingCommentReveal = nil

        // 印のポップオーバーで直す
        editor.showCommentPopover(forLine: 2)
        let shown = try #require(editor.commentPopoverController)
        #expect(shown.items.map(\.id) == [draft.id.rawValue])
        shown.edit(draft.id.rawValue)
        let editing = try #require(shown.cells[draft.id.rawValue])
        editing.textView.string = "Merge them."
        editing.textDidChange(Notification(name: NSText.didChangeNotification, object: editing.textView))
        shown.save(draft.id.rawValue)
        #expect(controller.session.reviewComments.comment(draft.id)?.body == "Merge them.")
        #expect(shown.cells[draft.id.rawValue]?.isEditing == false)

        // 下書きの一覧から消すと、印も消える
        controller.session.reviewComments.remove(draft.id)
        editor.updateReviewComments()
        #expect(editor.editor?.gutter.commentLines.isEmpty == true)
        #expect(editor.commentPopoverController == nil)
    }

    /// 「すべて送信」はすべての下書きを 1 つの発言にして今のセッションに送り、送った下書きを消す。ターンの間は送れない（AG-04）
    @Test func sendingReviewCommentsUsesOnePrompt() async throws {
        defer { closeAll() }
        try Data("one\ntwo\n".utf8).write(to: temporaryDirectory.appending(path: "a.swift"))
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        let panel = controller.agentPanel
        let comments = controller.session.reviewComments
        comments.add(source: .editor(WorkspacePath("a.swift")!), side: .new, lines: 0...0, excerpt: ["one"], body: "First")
        comments.add(source: .editor(WorkspacePath("a.swift")!), side: .new, lines: 1...1, excerpt: ["two"], body: "Second")
        #expect(panel.sendableReviewTargets == [.currentSession, .newSession])
        let expected = ReviewPrompt.text(for: comments.drafts, workspacePrefix: [], labels: ReviewDraftsPresentation.promptLabels)

        panel.sendReviewDrafts(to: .currentSession)
        await panel.reviewSendTask?.value
        let session = try #require(provider.lastSession)
        #expect(session.prompts == [[.text(expected)]])
        #expect(comments.drafts.isEmpty)

        // ターンの間は送れず、下書きは残る
        comments.add(source: .editor(WorkspacePath("a.swift")!), side: .new, lines: 0...0, excerpt: ["one"], body: "Third")
        #expect(panel.sendableReviewTargets.isEmpty)
        panel.sendReviewDrafts(to: .currentSession)
        #expect(comments.drafts.count == 1)

        // 新しいセッションへ送る
        session.emit(.turnEnded("turn-1", .endTurn))
        await AgentTestSupport.settle()
        #expect(panel.sendableReviewTargets.contains(.newSession))
        panel.sendReviewDrafts(to: .newSession)
        await panel.reviewSendTask?.value
        let second = try #require(provider.lastSession)
        #expect(second !== session)
        #expect(second.prompts.count == 1)
        #expect(comments.drafts.isEmpty)
        second.emit(.turnEnded("turn-1", .endTurn))
        await AgentTestSupport.settle()
        await controller.closeAgentArea()?.value
    }

    /// 一覧の送信先と「すべて送信」は、送れる送信先に合わせて有効になる
    @Test func draftsListOffersOnlySendableTargets() throws {
        let comments = ReviewComments()
        comments.add(source: .editor(WorkspacePath("a.swift")!), side: .new, lines: 0...0, excerpt: [], body: "x")
        let list = ReviewDraftsViewController(reviewComments: comments)
        var sent: [ReviewSendTarget] = []
        list.onSend = { sent.append($0) }
        _ = list.view
        #expect(!list.sendButton.isEnabled)
        list.sendableTargets = [.currentSession]
        #expect(list.sendButton.isEnabled)
        #expect(list.selectedTarget == .currentSession)
        #expect(list.targetPopUp.item(at: 1)?.isEnabled == false)
        list.sendAll(nil)
        #expect(sent == [.currentSession])
        list.sendableTargets = [.currentSession, .newSession]
        list.targetPopUp.selectItem(at: 1)
        list.targetChanged(nil)
        list.sendAll(nil)
        #expect(sent == [.currentSession, .newSession])
        list.sendableTargets = []
        #expect(!list.sendButton.isEnabled)
        #expect(list.sendButton.toolTip == ReviewDraftsPresentation.cannotSendToolTip)
    }

    /// インスペクタを畳んでいる間は CLI を探さない（ウィンドウを開くたびに CLI を起動しない）。開いたら探す
    @Test func detectionWaitsForTheInspector() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let controller = try makeWindowController(provider: provider)
        try #require(controller.splitViewController.inspectorItem).isCollapsed = true
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        #expect(provider.detectCount.withLock { $0 } == 0)

        controller.showAgentPanel()
        controller.updateAgentDetection()
        await controller.agentPanel.model.waitForDetection()
        #expect(provider.detectCount.withLock { $0 } == 1)
    }

    /// 制限モードではセッションを作らず、CLI も探さない（WS-07）
    @Test func restrictedModeDoesNotDetectOrStart() async throws {
        defer { closeAll() }
        let provider = FakeProvider()
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "TrustState", directoryHint: .isDirectory))
        let policy = WorkspaceTrustPolicy.ask(store: WorkspaceTrustStore(storage: storage), prompter: FakeTrustPrompter())
        let controller = try makeWindowController(provider: provider, trust: policy)
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        #expect(provider.detectCount.withLock { $0 } == 0)
        #expect(controller.agentPanel.model.state.banner == .restricted)
        #expect(!controller.validateMenuItem(newSessionItem()))
        #expect(!(await controller.agentPanel.model.send("Hi")))
        #expect(provider.lastSession == nil)
    }
}
