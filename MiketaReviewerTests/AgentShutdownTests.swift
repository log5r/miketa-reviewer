import AgentKit
import AppKit
import Foundation
@testable import MiketaReviewer
import Synchronization
import Testing
import WorkspaceKit

/// 画面に出さない、エージェントを終える前の確認。求められた場面を記録し、決めておいた答えを返す
@MainActor
final class FakeAgentStopPrompter: AgentStopPrompting {
    struct Request: Equatable {
        var reason: AgentStopReason
        var onWindow: Bool
    }

    /// 確認の答え（前から使う。尽きたら続ける）
    var answers: [Bool] = []
    /// 確認を求められたときに呼ぶ（確認の間の操作を模す）
    var onConfirm: (@MainActor (AgentStopReason) async -> Void)?
    private(set) var requests: [Request] = []

    func confirmStop(_ reason: AgentStopReason, on window: NSWindow?) async -> Bool {
        requests.append(Request(reason: reason, onWindow: window != nil))
        await onConfirm?(reason)
        return answers.isEmpty ? true : answers.removeFirst()
    }
}

/// ウィンドウを閉じる、終了する、信頼を取り消すときのエージェントの扱い（T76。NFR-05、WS-07、AG-03。設計書 2.2）
@MainActor
final class AgentShutdownTests {
    typealias FakeProvider = AgentTestSupport.FakeProvider

    private let temporaryDirectory: URL
    private let storage: StateStorage
    private let trustStore: WorkspaceTrustStore
    private let provider = FakeProvider()
    private let stopPrompter = FakeAgentStopPrompter()
    private let unsavedPrompter = FakeUnsavedChangesPrompter()
    private let trustPrompter = FakeTrustPrompter()
    /// `presentWindow` に渡されたウィンドウ（前面に出そうとした順）
    private var presented: [WorkspaceWindowController] = []
    private var managers: [WorkspaceWindowManager] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "AgentShutdownTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        trustStore = WorkspaceTrustStore(storage: storage)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeManager(trust: WorkspaceTrustPolicy = .assumeTrusted) -> WorkspaceWindowManager {
        let manager = WorkspaceWindowManager(
            stateStorage: storage,
            trustPolicy: trust,
            settings: EditorTestSupport.makeSettings(),
            unsavedChangesPrompter: unsavedPrompter,
            agentStopPrompter: stopPrompter,
            agentHosting: AgentTestSupport.FakeHosting(provider: provider)
        ) { [unowned self] in presented.append($0) }
        managers.append(manager)
        return manager
    }

    private func makeFolder(_ name: String, texts: [String: String] = [:]) throws -> URL {
        let folder = temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, text) in texts {
            try Data(text.utf8).write(to: folder.appending(path: path))
        }
        return folder
    }

    /// ウィンドウを閉じ、エージェントのセッションと状態の保存が終わるまで待つ
    private func closeAll() async {
        for manager in managers {
            for controller in manager.windowControllers {
                controller.window?.close()
            }
            await manager.stopAllAgentSessions()
            await manager.saveAllWorkspaceStates()
        }
    }

    /// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 10 秒）
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// エージェントを作業中にする（送ってターンを始める）。始めたセッションを返す
    private func startTurn(in controller: WorkspaceWindowController) async throws -> AgentTestSupport.FakeSession {
        let model = controller.agentPanel.model
        await model.waitForDetection()
        let before = provider.sessions.withLock { $0.count }
        #expect(await model.send("Hello"))
        #expect(provider.sessions.withLock { $0.count } == before + 1)
        let session = try #require(provider.lastSession)
        #expect(controller.isAgentWorking)
        return session
    }

    // MARK: - ウィンドウを閉じる

    /// 作業中でなければ確かめずに閉じる
    @Test func closingAnIdleWindowDoesNotAsk() async throws {
        defer { await closeAll() }
        let controller = try await makeManager().openWorkspace(at: try makeFolder("Project"))
        await controller.agentPanel.model.waitForDetection()
        #expect(!controller.isAgentWorking)

        #expect(controller.windowShouldClose(try #require(controller.window)))
        #expect(stopPrompter.requests.isEmpty)
    }

    /// 作業中なら、ウィンドウのシートで確かめる。キャンセルならウィンドウもエージェントもそのまま。確認の間は閉じる流れを重ねない
    @Test func cancellingTheCloseConfirmationKeepsTheAgent() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let controller = try await manager.openWorkspace(at: try makeFolder("Project"))
        let session = try await startTurn(in: controller)
        let window = try #require(controller.window)
        var closesAgainDuringConfirmation: Bool?
        stopPrompter.onConfirm = { _ in
            closesAgainDuringConfirmation = controller.windowShouldClose(window)
        }
        stopPrompter.answers = [false]

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(stopPrompter.requests == [.init(reason: .closingWindow, onWindow: true)])
        #expect(closesAgainDuringConfirmation == false)
        #expect(stopPrompter.requests.count == 1)
        #expect(manager.windowControllers.contains { $0 === controller })
        #expect(!session.isClosed)
        #expect(controller.isAgentWorking)
        #expect(!controller.isClosingWithReview)
    }

    /// 続けるなら、未保存の確認に進んでから閉じ、セッションを閉じる。セッションの参照は状態に残る（次に開いたときに再開できる）
    @Test func confirmingTheCloseReviewsUnsavedChangesThenStopsTheAgent() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let controller = try await manager.openWorkspace(at: try makeFolder("Project", texts: ["a.txt": "a\n"]))
        let document = controller.session.documents.open(EditorTabsFixture.path("a.txt"), presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        // 送る前に保存する設定（T75）があるので、送ってから編集する
        let session = try await startTurn(in: controller)
        try #require(document.textDocument).buffer.replaceCharacters(in: 0..<0, with: "x")
        await waitUntil { controller.stateKeeper.windowState.agent.session != nil }
        var unsavedEventsAtConfirmation: Int?
        stopPrompter.onConfirm = { [unsavedPrompter] _ in
            unsavedEventsAtConfirmation = unsavedPrompter.events.count
        }
        unsavedPrompter.saveChangesAnswers = [.dontSave]

        #expect(!controller.windowShouldClose(try #require(controller.window)))
        await controller.closeFlowTask?.value

        #expect(unsavedEventsAtConfirmation == 0)
        #expect(unsavedPrompter.events == [.saveChanges("a.txt")])
        #expect(!manager.windowControllers.contains { $0 === controller })
        await manager.stopAllAgentSessions()
        #expect(session.isClosed)
        #expect(controller.stateKeeper.windowState.agent.session?.id == "session-1")
    }

    /// 未保存の確認でキャンセルしたら閉じない（エージェントの確認は済んでいても、セッションは閉じない）
    @Test func cancellingTheUnsavedReviewAfterConfirmingKeepsTheWindow() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let controller = try await manager.openWorkspace(at: try makeFolder("Project", texts: ["a.txt": "a\n"]))
        let document = controller.session.documents.open(EditorTabsFixture.path("a.txt"), presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        let session = try await startTurn(in: controller)
        try #require(document.textDocument).buffer.replaceCharacters(in: 0..<0, with: "x")
        unsavedPrompter.saveChangesAnswers = [.cancel]

        #expect(!controller.windowShouldClose(try #require(controller.window)))
        await controller.closeFlowTask?.value

        #expect(stopPrompter.requests.count == 1)
        #expect(manager.windowControllers.contains { $0 === controller })
        #expect(!session.isClosed)
    }

    // MARK: - 終了

    /// 作業中のウィンドウがなければ確かめない
    @Test func quittingWithoutWorkingAgentsDoesNotAsk() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let controller = try await manager.openWorkspace(at: try makeFolder("Project"))
        await controller.agentPanel.model.waitForDetection()

        #expect(await manager.confirmStoppingAgentsBeforeTermination())
        #expect(stopPrompter.requests.isEmpty)
    }

    /// 作業中のウィンドウが 1 つなら、そのウィンドウを前に出してシートで確かめる
    @Test func quittingWithOneWorkingWindowAsksOnThatWindow() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let idle = try await manager.openWorkspace(at: try makeFolder("Idle"))
        await idle.agentPanel.model.waitForDetection()
        let working = try await manager.openWorkspace(at: try makeFolder("Working"))
        _ = try await startTurn(in: working)
        presented.removeAll()
        stopPrompter.answers = [false]

        #expect(await manager.confirmStoppingAgentsBeforeTermination() == false)

        #expect(presented.map(ObjectIdentifier.init) == [ObjectIdentifier(working)])
        #expect(stopPrompter.requests == [.init(reason: .quitting(count: 1), onWindow: true)])
    }

    /// 作業中のウィンドウが 2 つ以上なら、数を出してアプリのモーダルで 1 回確かめる。続けたら、開いているウィンドウと
    /// 閉じたばかりのウィンドウのセッションをすべて閉じる
    @Test func quittingWithSeveralWorkingWindowsAsksOnceAndStopsAll() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let first = try await manager.openWorkspace(at: try makeFolder("First"))
        let firstSession = try await startTurn(in: first)
        let second = try await manager.openWorkspace(at: try makeFolder("Second"))
        let secondSession = try await startTurn(in: second)
        let closed = try await manager.openWorkspace(at: try makeFolder("Closed"))
        let closedSession = try await startTurn(in: closed)
        closed.window?.close()
        presented.removeAll()

        #expect(await manager.confirmStoppingAgentsBeforeTermination())
        #expect(stopPrompter.requests == [.init(reason: .quitting(count: 2), onWindow: false)])
        #expect(presented.isEmpty)

        await manager.stopAllAgentSessions()
        #expect(firstSession.isClosed)
        #expect(secondSession.isClosed)
        #expect(closedSession.isClosed)
        // 開いているウィンドウの購読は止めない（終了の流れがやり直しになっても、パネルは動く）
        #expect(manager.windowControllers.count == 2)
        #expect(!first.isAgentWorking)
    }

    /// 閉じる確認の最中なら、確認を重ねずに終了をやめる
    @Test func quittingWhileAWindowIsConfirmingIsCancelled() async throws {
        defer { await closeAll() }
        let manager = makeManager()
        let controller = try await manager.openWorkspace(at: try makeFolder("Project"))
        _ = try await startTurn(in: controller)
        var terminationResult: Bool?
        stopPrompter.onConfirm = { reason in
            guard reason == .closingWindow else { return }
            terminationResult = await manager.confirmStoppingAgentsBeforeTermination()
        }
        stopPrompter.answers = [false]

        #expect(!controller.windowShouldClose(try #require(controller.window)))
        await controller.closeFlowTask?.value

        #expect(terminationResult == false)
        #expect(stopPrompter.requests.map(\.reason) == [.closingWindow])
    }

    // MARK: - 信頼の取り消し

    /// 作業中なら、取り消しの確認にエージェントの中断を書く。取り消したらセッションを閉じる
    @Test(arguments: [true, false])
    func revokingTrustStopsTheAgent(working: Bool) async throws {
        defer { await closeAll() }
        let manager = makeManager(trust: .ask(store: trustStore, prompter: trustPrompter))
        let folder = try makeFolder("Trusted")
        try await trustStore.record(.trusted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)
        #expect(controller.session.isTrusted)
        let session = try await startTurn(in: controller)
        if !working {
            session.emit(.turnEnded("turn-1", .endTurn))
            await AgentTestSupport.settle()
            #expect(!controller.isAgentWorking)
        }

        controller.revokeWorkspaceTrust(nil)
        await controller.trustRevocation?.value

        #expect(trustPrompter.revokeInterruptions == [working])
        #expect(!controller.session.isTrusted)
        #expect(session.isClosed)
        #expect(stopPrompter.requests.isEmpty)
    }

    /// 取り消しをキャンセルしたら、セッションは閉じない
    @Test func cancellingRevokeKeepsTheAgent() async throws {
        defer { await closeAll() }
        trustPrompter.revokeAnswer = false
        let manager = makeManager(trust: .ask(store: trustStore, prompter: trustPrompter))
        let folder = try makeFolder("Trusted")
        try await trustStore.record(.trusted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)
        let session = try await startTurn(in: controller)

        controller.revokeWorkspaceTrust(nil)
        await controller.trustRevocation?.value

        #expect(controller.session.isTrusted)
        #expect(!session.isClosed)
    }

    // MARK: - 確認の組み立て

    /// 続ける操作（「閉じる」「終了」）が既定（Return）、「キャンセル」が Esc（言語によらずキーを明示する）
    @Test(arguments: [AgentStopReason.closingWindow, .quitting(count: 1), .quitting(count: 3)])
    func alertDefaultsToStopping(reason: AgentStopReason) {
        let alert = AgentStopAlert.makeAlert(reason)

        let stopTitle = reason == .closingWindow ? String(localized: "Close") : String(localized: "Quit")
        #expect(alert.buttons.map(\.title) == [stopTitle, String(localized: "Cancel")])
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].keyEquivalent == "\u{1b}")
        #expect(alert.buttons.map { $0.accessibilityIdentifier() } == [
            AgentStopAlert.ButtonIdentifier.stop, AgentStopAlert.ButtonIdentifier.cancel,
        ])
        #expect(!alert.informativeText.isEmpty)
        #expect(alert.messageText.contains("3") == (reason == .quitting(count: 3)))
    }

    /// 取り消しの確認は、作業中のときだけエージェントの中断を書く
    @Test func revokeAlertMentionsTheAgentOnlyWhenWorking() {
        let sentence = AgentStopAlert.revokeInterruptsAgent
        #expect(WorkspaceTrustAlert.makeRevokeAlert(folderName: "Project", interruptsAgent: true).informativeText.contains(sentence))
        #expect(!WorkspaceTrustAlert.makeRevokeAlert(folderName: "Project", interruptsAgent: false).informativeText.contains(sentence))
    }
}
