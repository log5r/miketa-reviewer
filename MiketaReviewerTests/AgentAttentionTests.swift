import AgentKit
import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import UserNotifications
import WorkspaceKit

/// 通知センターの代わり。出した通知を残す
@MainActor
final class FakeNotificationPoster: AgentNotificationPosting {
    private(set) var posted: [AgentNotification] = []

    func post(_ notification: AgentNotification) async {
        posted.append(notification)
    }
}

/// エージェントの通知（T74。設計書 2.2 の「エージェントの通知」。仕様 AG-11）
@MainActor
final class AgentAttentionTests {
    private let poster = FakeNotificationPoster()
    private var isActive = false
    private var badges: [String?] = []
    private lazy var center = AgentAttentionCenter(
        poster: poster,
        isAppActive: { [unowned self] in self.isActive },
        setBadge: { [unowned self] in self.badges.append($0) }
    )

    private func settle() async {
        await center.postingTask?.value
    }

    /// アプリが前面なら知らせない。背面なら通知を出し、バッジに数を出す。前面になったらバッジを消す
    @Test func notifiesOnlyInTheBackground() async {
        isActive = true
        center.notify(.turnEnded(.endTurn), workspaceID: "ws1", folderName: "Project")
        await settle()
        #expect(poster.posted.isEmpty)
        #expect(badges.isEmpty)

        isActive = false
        center.notify(.turnEnded(.endTurn), workspaceID: "ws1", folderName: "Project")
        center.notify(.permissionRequested("Run swift test"), workspaceID: "ws2", folderName: "Other")
        await settle()
        #expect(poster.posted == [
            AgentNotification(
                workspaceID: "ws1", title: "Project", body: AgentAttentionPresentation.body(for: .turnEnded(.endTurn))!
            ),
            AgentNotification(
                workspaceID: "ws2", title: "Other", body: AgentAttentionPresentation.body(for: .permissionRequested("Run swift test"))!
            ),
        ])
        #expect(badges == ["1", "2"])
        #expect(center.pendingCount == 2)

        isActive = true
        center.appDidBecomeActive()
        #expect(badges.last == .some(nil))
        #expect(center.pendingCount == 0)
        // 数がなければ消し直さない
        center.appDidBecomeActive()
        #expect(badges.count == 3)
    }

    /// 利用者が止めたターンは知らせない
    @Test func cancelledTurnsAreNotNotified() async {
        center.notify(.turnEnded(.cancelled), workspaceID: "ws1", folderName: "Project")
        await settle()
        #expect(poster.posted.isEmpty)
        #expect(badges.isEmpty)
    }

    /// 終わり方ごとの本文と、権限要求の本文（ツール呼び出しの題を含む）
    @Test func bodiesFollowTheEvent() {
        let ended = AgentAttentionPresentation.body(for: .turnEnded(.endTurn))
        let failed = AgentAttentionPresentation.body(for: .turnEnded(.error(message: "boom")))
        let stopped = AgentAttentionPresentation.body(for: .turnEnded(.maxTokens))
        #expect(Set([ended, failed, stopped]).count == 3)
        #expect(AgentAttentionPresentation.body(for: .turnEnded(.refusal)) == stopped)
        #expect(AgentAttentionPresentation.body(for: .permissionRequested("Edit a.swift"))?.contains("Edit a.swift") == true)
        #expect(AgentAttentionPresentation.badgeLabel(count: 0) == nil)
        #expect(AgentAttentionPresentation.badgeLabel(count: 3) == 3.formatted())
    }

    /// 許可の状態は出すたびに読む。まだなら尋ね、断られていれば出さず、後で許可されれば出す
    @Test func authorizationIsCheckedEveryTime() {
        #expect(UserNotificationPoster.step(for: .notDetermined) == .request)
        #expect(UserNotificationPoster.step(for: .denied) == .skip)
        #expect(UserNotificationPoster.step(for: .authorized) == .post)
        #expect(UserNotificationPoster.step(for: .provisional) == .post)
    }

    /// 通知を押すと、そのワークスペースを前に出す先に渡す
    @Test func openingANotificationActivatesItsWorkspace() {
        var activated: [String] = []
        center.onActivateWorkspace = { activated.append($0) }
        center.didOpenNotification(workspaceID: "ws1")
        #expect(activated == ["ws1"])
    }

    /// ウィンドウの受け手は、ターンの終わりと権限要求を、ワークスペースの識別子とフォルダの名前を添えて渡す
    @Test func turnNotifierForwardsWithTheWorkspace() async {
        let notifier = AgentTurnNotifier(center: center, workspaceID: "ws1", folderName: "Project")
        notifier.turnDidEnd(TurnSummary(
            turn: "turn-1", stopReason: .endTurn, start: nil, end: nil, comparison: .notRepository, headChanged: false, excluded: []
        ))
        let call = ToolCall(id: "tool-1", name: "Bash", kind: .execute, title: "Run swift test", status: .pending)
        notifier.permissionRequested(PermissionRequest(id: "perm-1", toolCall: call, options: []))
        await settle()
        #expect(poster.posted.map(\.workspaceID) == ["ws1", "ws1"])
        #expect(poster.posted.map(\.title) == ["Project", "Project"])
        #expect(poster.posted.last?.body == AgentAttentionPresentation.body(for: .permissionRequested("Run swift test")))
    }
}

/// 通知を押したときに前に出すウィンドウ（T74）
@MainActor
final class AgentAttentionWindowTests {
    private let temporaryDirectory: URL
    private lazy var manager = WorkspaceWindowManager(
        stateStorage: StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory)),
        trustPolicy: .assumeTrusted,
        settings: EditorTestSupport.makeSettings()
    ) { _ in }

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "AgentAttentionWindowTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory.appending(path: "A"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temporaryDirectory.appending(path: "B"), withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    @Test func workspaceIDFindsItsWindow() async throws {
        let first = try await manager.openWorkspace(at: temporaryDirectory.appending(path: "A"))
        let second = try await manager.openWorkspace(at: temporaryDirectory.appending(path: "B"))
        #expect(manager.windowController(forWorkspaceID: first.stateKeeper.workspaceID.hexDigest) === first)
        #expect(manager.windowController(forWorkspaceID: second.stateKeeper.workspaceID.hexDigest) === second)
        #expect(manager.windowController(forWorkspaceID: "missing") == nil)
        for controller in manager.windowControllers {
            controller.window?.close()
        }
        await manager.saveAllWorkspaceStates()
    }
}

/// ツールバーのエージェントの項目（T74。仕様 3.1、NFR-09）
@MainActor
struct AgentToolbarStatusTests {
    private static func state(banner: AgentPanelState.Banner? = nil, busy: Bool = false) -> AgentPanelState {
        var state = AgentPanelState(
            hasAgent: true, isTrusted: true, isRepository: true, detection: .notStarted, session: nil,
            isStarting: false, isTurnActive: busy, hasConversation: false
        )
        state.banner = banner
        return state
    }

    /// 権限待ちが作業中より先。セッションがない、使えない、制限モードでは隠す
    @Test func statusFollowsThePanel() {
        #expect(AgentToolbarStatus.make(state: Self.state(), hasSession: false, hasPendingPermission: false) == nil)
        #expect(AgentToolbarStatus.make(state: Self.state(banner: .unavailable), hasSession: true, hasPendingPermission: false) == nil)
        #expect(AgentToolbarStatus.make(state: Self.state(banner: .restricted), hasSession: true, hasPendingPermission: false) == nil)
        #expect(AgentToolbarStatus.make(state: Self.state(), hasSession: true, hasPendingPermission: false) == .idle)
        #expect(AgentToolbarStatus.make(state: Self.state(busy: true), hasSession: true, hasPendingPermission: false) == .working)
        #expect(AgentToolbarStatus.make(state: Self.state(busy: true), hasSession: true, hasPendingPermission: true) == .awaitingPermission)
    }

    /// 項目は隠して作り、状態を当てると記号と文字、ヘルプタグ、読み上げの値が変わる。押すと対話パネルを出す
    @Test func itemShowsTheStatus() throws {
        let toolbar = WorkspaceToolbar(hasInspector: true)
        let item = try #require(toolbar.toolbar(
            toolbar.toolbar, itemForItemIdentifier: WorkspaceToolbar.agentStatusItemIdentifier, willBeInsertedIntoToolbar: true
        ))
        #expect(item.isHidden)
        #expect(item.label == WorkspaceToolbar.agentStatusLabel)
        let button = try #require(item.view as? NSButton)
        #expect(button.action == #selector(WorkspaceWindowController.showAgentPanelFromToolbar(_:)))
        #expect(button.accessibilityIdentifier() == WorkspaceToolbar.agentStatusAccessibilityIdentifier)

        WorkspaceToolbar.apply(.awaitingPermission, to: item)
        #expect(!item.isHidden)
        #expect(button.title == AgentToolbarStatus.awaitingPermission.title)
        #expect(button.accessibilityValue() as? String == AgentToolbarStatus.awaitingPermission.title)
        #expect(button.toolTip == AgentToolbarStatus.awaitingPermission.help)
        #expect(button.image != nil)

        WorkspaceToolbar.apply(nil, to: item)
        #expect(item.isHidden)
        // 3 つの状態は文字でも記号でも見分けられる（色だけに頼らない）
        let all: [AgentToolbarStatus] = [.idle, .working, .awaitingPermission]
        #expect(Set(all.map(\.title)).count == 3)
        #expect(Set(all.map(\.symbolName)).count == 3)
    }
}
