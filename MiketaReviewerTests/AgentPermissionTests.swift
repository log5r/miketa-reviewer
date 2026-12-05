import AgentKit
import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Synchronization
import Testing
import WorkspaceKit

/// 権限要求の行、権限モード、モデルと推論の強さ（設計書 2.3。AG-06、AG-08、AG-09、NFR-11。T67）
@MainActor
final class AgentPermissionTests {
    typealias FakeProvider = AgentTestSupport.FakeProvider
    typealias FakeHosting = AgentTestSupport.FakeHosting

    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "AgentPermissionTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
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

    private func makeWindowController(provider: FakeProvider) throws -> WorkspaceWindowController {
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

    /// 始めたセッションと、能力を読み終えたウィンドウ
    private func startedController(capabilities: AgentCapabilities = AgentCapabilities()) async throws
        -> (WorkspaceWindowController, AgentTestSupport.FakeSession) {
        let provider = FakeProvider()
        provider.sessionCapabilities.withLock { $0 = capabilities }
        let controller = try makeWindowController(provider: provider)
        await controller.prepare()
        await controller.agentPanel.model.waitForDetection()
        controller.startNewAgentSession(nil)
        await controller.agentCommandTask?.value
        let session = try #require(provider.lastSession)
        await AgentTestSupport.settle()
        return (controller, session)
    }

    private static let capabilities = AgentCapabilities(
        modes: [
            AgentMode(id: "default"), AgentMode(id: "acceptEdits"), AgentMode(id: "plan"),
            AgentMode(id: "auto", skipsPermissionPrompts: true), AgentMode(id: "bypassPermissions", skipsPermissionPrompts: true),
        ],
        currentMode: "default", canSwitchMode: true,
        models: [AgentModel(id: "sonnet", name: "Sonnet", efforts: ["low", "high"]), AgentModel(id: "haiku", name: "Haiku")],
        currentModel: "sonnet", canSwitchModel: true, currentEffort: "low", canChangeEffortDuringSession: true
    )

    private static func request(_ id: String = "request-1", options: [PermissionOption] = [.allowOnce, .allowAlways, .rejectOnce]) -> PermissionRequest {
        PermissionRequest(
            id: PermissionRequestID(id),
            toolCall: ToolCall(id: ToolCallID(id), name: "Bash", kind: .execute, title: "swift test", status: .pending, rawInput: nil),
            options: options
        )
    }

    // MARK: - 選択肢と応答

    /// 「常に許可」は CLI が選択肢に含めたときだけ出す。拒否の理由は前後の空白を除き、空なら付けない
    @Test func choicesAndDecisions() {
        #expect(PermissionChoice.choices(for: Self.request()) == [.allowOnce, .allowAlways, .deny])
        #expect(PermissionChoice.choices(for: Self.request(options: [.allowOnce, .rejectOnce])) == [.allowOnce, .deny])
        #expect(PermissionChoice.allowOnce.decision() == .allowOnce)
        #expect(PermissionChoice.allowAlways.decision() == .allow(always: true, revisedEdit: nil))
        #expect(PermissionChoice.deny.decision(reason: "  Use the test plan  \n") == .reject(always: false, reason: "Use the test plan"))
        #expect(PermissionChoice.deny.decision(reason: "  ") == .reject(always: false, reason: nil))
        #expect(PermissionChoice.deny.decision() == .reject(always: false, reason: nil))
    }

    /// 待っている要求は、題、詳細、ボタンを出す。応えた後は状態を添え、ボタンを消す
    @Test func permissionRowsShowChoicesUntilAnswered() {
        let request = Self.request()
        let pending = ChatRowPresentation.content(for: .permissionRequest(request, .pending))
        #expect(pending.style == .permission)
        #expect(pending.permissionChoices == [.allowOnce, .allowAlways, .deny])
        #expect(pending.disclosure == nil)
        #expect(pending.text.string.hasPrefix(AgentStrings.permissionRequested(title: AgentStrings.toolSummary(.execute, name: "Bash", subject: "swift test"))))

        let states: [(PermissionRequestState, String)] = [
            (.decided(.allowOnce), AgentStrings.permissionAllowed),
            (.decided(.allow(always: true, revisedEdit: nil)), AgentStrings.permissionAllowedAlways),
            (.decided(.reject(always: false, reason: nil)), AgentStrings.permissionDenied),
            (.decided(.reject(always: false, reason: "Not now")), AgentStrings.permissionDenied(reason: "Not now")),
            (.resolved, AgentStrings.permissionWithdrawn),
        ]
        for (state, status) in states {
            let row = ChatRowPresentation.content(for: .permissionRequest(request, state))
            #expect(row.permissionChoices.isEmpty)
            #expect(row.text.string.components(separatedBy: "\n").dropFirst().first == status)
        }
    }

    /// ボタンの列の分だけ行が高くなり、セルはボタンを選択肢の順に出す
    @Test func permissionRowHasButtons() {
        let pending = ChatRowPresentation.content(for: .permissionRequest(Self.request(), .pending))
        let answered = ChatRowPresentation.content(for: .permissionRequest(Self.request(), .decided(.allowOnce)))
        #expect(ChatRowLayout.height(of: pending, rowWidth: 320) > ChatRowLayout.height(of: answered, rowWidth: 320))

        let cell = ChatRowCellView()
        var chosen: [PermissionChoice] = []
        cell.onPermissionChoice = { chosen.append($0) }
        cell.configure(pending)
        #expect(cell.choiceButtons.map(\.title) == [AgentStrings.allowOnce, AgentStrings.allowAlways, AgentStrings.deny])
        cell.choiceButtons[1].performClick(nil)
        #expect(chosen == [.allowAlways])
        cell.configure(answered)
        #expect(cell.choiceStack.isHidden)
    }

    /// 行のボタンとメニューの項目は、CLI に応答を送り、記録して行の状態を変える。拒否は理由を尋ね、取りやめたら送らない
    @Test func answeringFromTheRowAndTheMenu() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController()
        let panel = controller.agentPanel
        let model = panel.model
        let allowItem = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.allowAgentPermissionOnce(_:)), keyEquivalent: "")
        let alwaysItem = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.allowAgentPermissionAlways(_:)), keyEquivalent: "")
        #expect(!controller.validateMenuItem(allowItem))

        #expect(await model.send("Run the tests"))
        session.emit(.permissionRequest(Self.request("request-1")))
        await AgentTestSupport.settle()
        #expect(model.pendingPermissionRequest?.id == "request-1")
        #expect(controller.validateMenuItem(allowItem))
        #expect(controller.validateMenuItem(alwaysItem))

        let itemID = try #require(controller.agentArea?.conversation.items.last?.id)
        panel.update(controller.agentArea?.conversation.items ?? [])
        panel.choose(.allowOnce, forItemWithID: itemID)
        await panel.respondTask?.value
        await AgentTestSupport.settle()
        #expect(session.responses.withLock { $0 } == [.allowOnce])
        #expect(controller.agentArea?.conversation.items.last?.content == .permissionRequest(Self.request("request-1"), .decided(.allowOnce)))
        #expect(model.pendingPermissionRequest == nil)

        // 拒否を取りやめたら送らない
        session.emit(.permissionRequest(Self.request("request-2", options: [.allowOnce, .rejectOnce])))
        await AgentTestSupport.settle()
        #expect(!controller.validateMenuItem(alwaysItem))
        panel.asksDenyReason = { nil }
        controller.denyAgentPermission(nil)
        await panel.respondTask?.value
        #expect(session.responses.withLock { $0.count } == 1)

        // 理由を付けて拒否する
        panel.asksDenyReason = { "Use the fast test plan" }
        controller.denyAgentPermission(nil)
        await panel.respondTask?.value
        await AgentTestSupport.settle()
        #expect(session.responses.withLock { $0.last } == .reject(always: false, reason: "Use the fast test plan"))
        #expect(model.pendingPermissionRequest == nil)
        session.emit(.turnEnded("turn-1", .endTurn))
        await AgentTestSupport.settle()
        await controller.closeAgentArea()?.value
    }

    // MARK: - モードとモデル

    /// セッションがない、候補がないときは出さない。切り替えられないときとターン中は無効にする
    @Test func controlsFollowTheCapabilities() {
        #expect(AgentControlsState(capabilities: nil, isTurnActive: false).mode.isHidden)
        let empty = AgentControlsState(capabilities: AgentCapabilities(), isTurnActive: false)
        #expect(empty.mode.isHidden && empty.model.isHidden && empty.effort.isHidden)

        let idle = AgentControlsState(capabilities: Self.capabilities, isTurnActive: false)
        #expect(idle.mode.items.map(\.title) == [
            AgentStrings.modeName("default", name: nil), AgentStrings.modeName("acceptEdits", name: nil), AgentStrings.modeName("plan", name: nil),
            AgentStrings.modeName("auto", name: nil), AgentStrings.modeName("bypassPermissions", name: nil),
        ])
        #expect(idle.mode.items.filter(\.needsWarning).map(\.id) == ["auto", "bypassPermissions"])
        #expect(idle.mode.selected == "default")
        #expect(idle.mode.isEnabled)
        #expect(idle.model.items.map(\.title) == ["Sonnet", "Haiku"])
        #expect(idle.effort.items.map(\.title) == ["Low", "High"])
        #expect(idle.effort.selected == "low")
        #expect(idle.effort.isEnabled)

        let turn = AgentControlsState(capabilities: Self.capabilities, isTurnActive: true)
        #expect(!turn.mode.isEnabled && !turn.model.isEnabled && !turn.effort.isEnabled)

        var fixed = Self.capabilities
        fixed.canSwitchMode = false
        fixed.canChangeEffortDuringSession = false
        fixed.currentModel = "haiku"
        let fixedState = AgentControlsState(capabilities: fixed, isTurnActive: false)
        #expect(!fixedState.mode.isEnabled)
        #expect(fixedState.model.isEnabled)
        // 推論の強さの候補は今のモデルのもの（Haiku にはない）
        #expect(fixedState.effort.isHidden)

        // 候補にない今の値（CLI が解決したモデルの ID）は先頭に足す。知らないモードは CLI の名前
        var unknown = Self.capabilities
        unknown.currentModel = "claude-sonnet-5-5"
        unknown.modes.append(AgentMode(id: "custom", name: "Custom"))
        let unknownState = AgentControlsState(capabilities: unknown, isTurnActive: false)
        #expect(unknownState.model.items.first == AgentControlsState.Item(id: "claude-sonnet-5-5", title: "claude-sonnet-5-5"))
        #expect(unknownState.model.selected == "claude-sonnet-5-5")
        #expect(unknownState.mode.items.last?.title == "Custom")

        // CLI が今の値を報告していなければ、先頭の候補でなく「既定」を選ぶ
        var unreported = Self.capabilities
        unreported.currentEffort = nil
        let unreportedState = AgentControlsState(capabilities: unreported, isTurnActive: false)
        #expect(unreportedState.effort.items.map(\.title) == [AgentStrings.defaultChoice, "Low", "High"])
        #expect(unreportedState.effort.selected == AgentControlsState.unknownID)
        #expect(unreportedState.effort.knownSelection == nil)
        #expect(unreportedState.effort.isEnabled)
    }

    /// 推論の強さが分からないとき、Low を選ぶと Low を送る。モデルだけを変えたときは推論の強さを渡さない
    @Test func unknownEffortIsNotSentAsTheFirstLevel() async throws {
        defer { closeAll() }
        var capabilities = Self.capabilities
        capabilities.currentEffort = nil
        capabilities.models[1].efforts = ["low"]
        let (controller, session) = try await startedController(capabilities: capabilities)
        let panel = controller.agentPanel
        #expect(panel.effortPopup.titleOfSelectedItem == AgentStrings.defaultChoice)

        panel.modelPopup.selectItem(at: 1)
        panel.chooseModel(panel.modelPopup)
        await panel.controlTask?.value
        #expect(session.modelChanges.withLock { $0.last?.0 } == "haiku")
        #expect(session.modelChanges.withLock { $0.last?.1 } == nil)

        panel.effortPopup.selectItem(at: 1)
        panel.chooseEffort(panel.effortPopup)
        await panel.controlTask?.value
        #expect(session.modelChanges.withLock { $0.last?.0 } == "haiku")
        #expect(session.modelChanges.withLock { $0.last?.1 } == "low")
        await controller.closeAgentArea()?.value
    }

    /// 権限確認を省略するモードは、警告で確かめてから切り替える。取りやめたら切り替えない（AG-08、NFR-11）
    @Test func skippingModesNeedConfirmation() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController(capabilities: Self.capabilities)
        let panel = controller.agentPanel
        #expect(!panel.modePopup.isHidden)
        #expect(panel.modePopup.titleOfSelectedItem == AgentStrings.modeName("default", name: nil))

        var warned: [String] = []
        panel.confirmsSkippingPermissions = { warned.append($0); return false }
        panel.modePopup.selectItem(at: 4)
        panel.chooseMode(panel.modePopup)
        await panel.controlTask?.value
        #expect(warned == [AgentStrings.modeName("bypassPermissions", name: nil)])
        #expect(session.currentCapabilities.withLock { $0.currentMode } == "default")
        #expect(panel.modePopup.indexOfSelectedItem == 0)

        panel.confirmsSkippingPermissions = { _ in true }
        panel.modePopup.selectItem(at: 3)
        panel.chooseMode(panel.modePopup)
        await panel.controlTask?.value
        #expect(session.currentCapabilities.withLock { $0.currentMode } == "auto")

        // 警告の要らないモードは、そのまま切り替える
        warned.removeAll()
        panel.confirmsSkippingPermissions = { warned.append($0); return false }
        panel.modePopup.selectItem(at: 2)
        panel.chooseMode(panel.modePopup)
        await panel.controlTask?.value
        #expect(warned.isEmpty)
        #expect(session.currentCapabilities.withLock { $0.currentMode } == "plan")
        #expect(panel.modePopup.indexOfSelectedItem == 2)
        await controller.closeAgentArea()?.value
    }

    /// モデルを変えると、新しいモデルにある推論の強さだけを渡す。推論の強さは今のモデルで変える（AG-09）
    @Test func switchingModelsAndEfforts() async throws {
        defer { closeAll() }
        let (controller, session) = try await startedController(capabilities: Self.capabilities)
        let panel = controller.agentPanel
        #expect(panel.effortPopup.itemTitles == ["Low", "High"])

        panel.effortPopup.selectItem(at: 1)
        panel.chooseEffort(panel.effortPopup)
        await panel.controlTask?.value
        #expect(session.modelChanges.withLock { $0.last?.0 } == "sonnet")
        #expect(session.modelChanges.withLock { $0.last?.1 } == "high")

        panel.modelPopup.selectItem(at: 1)
        panel.chooseModel(panel.modelPopup)
        await panel.controlTask?.value
        #expect(session.modelChanges.withLock { $0.last?.0 } == "haiku")
        #expect(session.modelChanges.withLock { $0.last?.1 } == nil)
        #expect(panel.effortPopup.isHidden)
        await controller.closeAgentArea()?.value
    }
}
