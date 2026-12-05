import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 画面に出さない信頼の確認。呼ばれた回数を記録し、決めておいた答えを返す
@MainActor
final class FakeTrustPrompter: WorkspaceTrustPrompting {
    /// シートを出せるか（偽物なので画面に出ていなくても出せることにできる）
    var canPresentSheet = true
    /// 初めて開くときの確認の答え。nil はボタン以外で閉じた
    var decisionAnswer: TrustDecision? = .restricted
    /// 真なら、初めて開くときの確認の答えを `answerPendingDecision()` まで返さない
    var holdsDecision = false
    /// 信頼済みに切り替える前の確認の答え
    var confirmationAnswer = true
    /// 信頼を取り消す前の確認の答え（T34）
    var revokeAnswer = true
    private(set) var decisionRequests: [String] = []
    private(set) var confirmationRequests: [String] = []
    private(set) var revokeRequests: [String] = []
    /// 取り消しの確認で、エージェントの中断を書くよう求められたか（T76）
    private(set) var revokeInterruptions: [Bool] = []
    private var pendingDecision: CheckedContinuation<TrustDecision?, Never>?

    func canPresent(on window: NSWindow) -> Bool {
        canPresentSheet
    }

    func askForDecision(folderName: String, on window: NSWindow) async -> TrustDecision? {
        decisionRequests.append(folderName)
        guard holdsDecision else { return decisionAnswer }
        return await withCheckedContinuation { pendingDecision = $0 }
    }

    func confirmTrust(folderName: String, on window: NSWindow) async -> Bool {
        confirmationRequests.append(folderName)
        return confirmationAnswer
    }

    func confirmRevoke(folderName: String, interruptsAgent: Bool, on window: NSWindow) async -> Bool {
        revokeRequests.append(folderName)
        revokeInterruptions.append(interruptsAgent)
        return revokeAnswer
    }

    func answerPendingDecision(_ decision: TrustDecision?) {
        pendingDecision?.resume(returning: decision)
        pendingDecision = nil
    }
}

/// 信頼確認と制限モード（WS-07、NFR-11。設計書 2.2）。ウィンドウは作るが画面には出さない。
@MainActor
final class WorkspaceTrustTests {
    private let temporaryDirectory: URL
    private let storage: StateStorage
    private let store: WorkspaceTrustStore
    private let prompter = FakeTrustPrompter()
    /// `presentWindow` に渡されたウィンドウと、そのときまでに確認を求められた回数
    private var presented: [(controller: WorkspaceWindowController, decisionRequests: Int)] = []
    private lazy var manager = makeManager(policy: .ask(store: store, prompter: prompter))

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "WorkspaceTrustTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        store = WorkspaceTrustStore(storage: storage)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeManager(policy: WorkspaceTrustPolicy) -> WorkspaceWindowManager {
        WorkspaceWindowManager(stateStorage: storage, trustPolicy: policy, settings: EditorTestSupport.makeSettings()) { [unowned self] controller in
            presented.append((controller, prompter.decisionRequests.count))
        }
    }

    private func makeFolder(_ name: String = "Project") throws -> URL {
        let url = temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// ウィンドウを閉じ、始まった状態の保存が終わるまで待つ
    private func closeAll(_ managers: WorkspaceWindowManager...) async {
        for manager in [manager] + managers {
            for controller in manager.windowControllers {
                controller.window?.close()
            }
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

    /// 確認は Task の中で求めるので、求められるまで待つ
    private func waitForDecisionRequests(_ count: Int) async {
        await waitUntil { prompter.decisionRequests.count >= count }
    }

    private func isIndicatorVisible(_ controller: WorkspaceWindowController) throws -> Bool {
        try !#require(controller.toolbar.restrictedModeItem).isHidden
    }

    // MARK: - 初めて開くフォルダ

    /// 記録のないフォルダは未確認で開き、ウィンドウを出した後に確認を求める。確認の前から制限モードの表示が出る。
    @Test func unrecordedFolderIsAskedAfterWindowIsPresented() async throws {
        defer { await closeAll() }
        prompter.holdsDecision = true
        let folder = try makeFolder("My Project")

        let controller = try await manager.openWorkspace(at: folder)

        #expect(presented.count == 1)
        #expect(presented.first?.decisionRequests == 0)
        await waitForDecisionRequests(1)
        #expect(prompter.decisionRequests == ["My Project"])
        #expect(controller.session.trust == .undetermined)
        #expect(!controller.session.isTrusted)
        #expect(controller.isPresentingTrustPrompt)
        #expect(try isIndicatorVisible(controller))
        prompter.answerPendingDecision(.restricted)
        await waitUntil { controller.session.trust != .undetermined }
    }

    @Test func choosingRestrictedModeIsRecordedAndShowsIndicator() async throws {
        defer { await closeAll() }
        prompter.decisionAnswer = .restricted
        let folder = try makeFolder()

        let controller = try await manager.openWorkspace(at: folder)
        await waitUntil { controller.session.trust != .undetermined }

        #expect(controller.session.trust == .restricted)
        #expect(!controller.isPresentingTrustPrompt)
        #expect(!controller.needsTrustDecision)
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == .restricted)
        #expect(try isIndicatorVisible(controller))
    }

    @Test func choosingTrustIsRecordedAndHidesIndicator() async throws {
        defer { await closeAll() }
        prompter.decisionAnswer = .trusted
        let folder = try makeFolder()

        let controller = try await manager.openWorkspace(at: folder)
        await waitUntil { controller.session.trust != .undetermined }

        #expect(controller.session.isTrusted)
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == .trusted)
        await waitUntil { (try? self.isIndicatorVisible(controller)) == false }
        #expect(try !isIndicatorVisible(controller))
    }

    /// ボタン以外で閉じた確認（アプリの終了など）は記録しない。未確認のまま、次に開くときにまた確認する。
    @Test func promptClosedWithoutChoiceRecordsNothing() async throws {
        defer { await closeAll() }
        prompter.decisionAnswer = nil
        let folder = try makeFolder()

        let first = try await manager.openWorkspace(at: folder)
        await waitUntil { !first.isPresentingTrustPrompt }

        #expect(first.session.trust == .undetermined)
        #expect(try isIndicatorVisible(first))
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == nil)
        #expect(!FileManager.default.fileExists(atPath: storage.trustFileURL.path(percentEncoded: false)))

        first.window?.close()
        prompter.decisionAnswer = .restricted
        let second = try await manager.openWorkspace(at: folder)
        await waitUntil { second.session.trust != .undetermined }
        #expect(prompter.decisionRequests.count == 2)
    }

    /// 確認中に同じフォルダが開かれ直しても、確認は 1 つだけ。
    @Test func reopeningWhileAskingDoesNotAskTwice() async throws {
        defer { await closeAll() }
        prompter.holdsDecision = true
        let folder = try makeFolder()

        let first = try await manager.openWorkspace(at: folder)
        let second = try await manager.openWorkspace(at: folder)

        #expect(first === second)
        await waitForDecisionRequests(1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(prompter.decisionRequests.count == 1)
        prompter.answerPendingDecision(.trusted)
        await waitUntil { first.session.trust != .undetermined }
        #expect(first.session.isTrusted)

        // 判定の後に開き直しても確認しない
        _ = try await manager.openWorkspace(at: folder)
        #expect(prompter.decisionRequests.count == 1)
    }

    /// シートを出せない（画面に出ていない、しまってある）間は保留し、出せるようになったら確認する。
    @Test func promptWaitsUntilWindowCanShowSheet() async throws {
        defer { await closeAll() }
        prompter.canPresentSheet = false
        let folder = try makeFolder()

        let controller = try await manager.openWorkspace(at: folder)

        #expect(prompter.decisionRequests.isEmpty)
        #expect(controller.needsTrustDecision)
        #expect(!controller.isPresentingTrustPrompt)

        prompter.canPresentSheet = true
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
        #expect(controller.isPresentingTrustPrompt)
        await waitForDecisionRequests(1)
        #expect(prompter.decisionRequests.count == 1)
        await waitUntil { controller.session.trust != .undetermined }
        #expect(controller.session.trust == .restricted)
    }

    // MARK: - 記録済みのフォルダ

    @Test(arguments: [TrustDecision.trusted, .restricted])
    func recordedFolderIsNotAsked(decision: TrustDecision) async throws {
        defer { await closeAll() }
        let folder = try makeFolder()
        try await store.record(decision, for: try WorkspaceID(folder: folder))

        let controller = try await manager.openWorkspace(at: folder)

        #expect(prompter.decisionRequests.isEmpty)
        #expect(!controller.isPresentingTrustPrompt)
        #expect(controller.session.trust == WorkspaceTrust(decision))
        #expect(!controller.needsTrustDecision)
        // 表示は、ウィンドウを出す前に当たっている
        #expect(try isIndicatorVisible(controller) == (decision == .restricted))
    }

    /// 別のパス表記（シンボリックリンク）で開いても、同じ記録で判定する。
    @Test func folderOpenedThroughSymbolicLinkUsesSameRecord() async throws {
        defer { await closeAll() }
        let folder = try makeFolder()
        let link = temporaryDirectory.appending(path: "Link", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        try await store.record(.trusted, for: try WorkspaceID(folder: folder))

        let controller = try await manager.openWorkspace(at: link)

        #expect(prompter.decisionRequests.isEmpty)
        #expect(!controller.isPresentingTrustPrompt)
        #expect(controller.session.isTrusted)
    }

    /// 記録が壊れていたら、未確認として確認を出す（信頼済みにしない）。
    @Test func brokenRecordIsAskedAgain() async throws {
        defer { await closeAll() }
        prompter.holdsDecision = true
        let folder = try makeFolder()
        try FileManager.default.createDirectory(at: storage.rootURL, withIntermediateDirectories: true)
        let path = try WorkspaceID.normalizedPath(of: folder)
        try Data(#"{"formatVersion": 7, "workspaces": {"\#(path)": {"decision": "trusted"}}}"#.utf8).write(to: storage.trustFileURL)

        let controller = try await manager.openWorkspace(at: folder)

        #expect(controller.session.trust == .undetermined)
        await waitForDecisionRequests(1)
        #expect(prompter.decisionRequests.count == 1)
        prompter.answerPendingDecision(.restricted)
        await waitUntil { controller.session.trust != .undetermined }
    }

    // MARK: - 復元

    private func restore(_ folder: URL) async throws -> NSWindow? {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(try WorkspaceID.normalizedPath(of: folder) as NSString, forKey: WorkspaceWindowController.folderPathRestorationKey)
        archiver.finishEncoding()
        let state = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        return await withCheckedContinuation { continuation in
            WorkspaceWindowRestoration.restoreWindow(
                withIdentifier: WorkspaceWindowController.restorationIdentifier, state: state, manager: manager
            ) { window, _ in
                continuation.resume(returning: window)
            }
        }
    }

    @Test func restoredWindowWithRecordIsNotAsked() async throws {
        defer { await closeAll() }
        let folder = try makeFolder()
        try await store.record(.trusted, for: try WorkspaceID(folder: folder))

        let window = try await restore(folder)

        let controller = try #require(manager.windowControllers.first)
        #expect(window === controller.window)
        #expect(controller.session.isTrusted)
        #expect(prompter.decisionRequests.isEmpty)
        #expect(!controller.isPresentingTrustPrompt)
        #expect(!controller.needsTrustDecision)
    }

    /// 記録がないまま復元した（記録が消えた）ら、ウィンドウが画面に出たときに確認する。
    @Test func restoredWindowWithoutRecordIsAskedWhenShown() async throws {
        defer { await closeAll() }
        prompter.canPresentSheet = false
        let folder = try makeFolder()

        _ = try await restore(folder)

        let controller = try #require(manager.windowControllers.first)
        #expect(presented.isEmpty)
        #expect(controller.session.trust == .undetermined)
        #expect(controller.needsTrustDecision)
        #expect(!controller.isPresentingTrustPrompt)
        #expect(prompter.decisionRequests.isEmpty)

        // AppKit がウィンドウを画面に出すと、保留していた確認を出す
        prompter.canPresentSheet = true
        controller.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification))
        await waitForDecisionRequests(1)
        #expect(prompter.decisionRequests.count == 1)
        await waitUntil { controller.session.trust != .undetermined }
    }

    // MARK: - 信頼済みへの切り替え

    /// `action` を target を nil にして送ったときに、`window` の中で受ける応答者（`NSApplication` と同じ順）。
    /// 画面に出していないウィンドウはキーウィンドウにならないので、`NSApplication` には探させずにここでたどる。
    private func target(for action: Selector, in window: NSWindow) -> AnyObject? {
        var responder: NSResponder? = window.firstResponder
        while let current = responder {
            if current.responds(to: action) {
                return current
            }
            responder = current.nextResponder
        }
        if let delegate = window.delegate, delegate.responds(to: action) {
            return delegate
        }
        return nil
    }

    /// ファイルメニューの「フォルダを信頼…」（`MainMenuBuilder` が作るもの）
    private func trustMenuItem() throws -> NSMenuItem {
        let fileMenu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[1].submenu)
        return try #require(fileMenu.items.first { $0.action == #selector(WorkspaceWindowController.trustWorkspace(_:)) })
    }

    /// ファイルメニューの「フォルダの信頼を取り消す…」（T34）
    private func revokeMenuItem() throws -> NSMenuItem {
        let fileMenu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[1].submenu)
        return try #require(fileMenu.items.first { $0.action == #selector(WorkspaceWindowController.revokeWorkspaceTrust(_:)) })
    }

    /// メニューの項目の有効・無効を、AppKit が決めるときと同じ受け手と方法で求める。受け手がなければ無効。
    private func validate(_ item: NSMenuItem, in window: NSWindow) throws -> Bool {
        guard let target = target(for: try #require(item.action), in: window) else { return false }
        if let validation = target as? NSMenuItemValidation {
            return validation.validateMenuItem(item)
        }
        return true
    }

    @Test func fileMenuHasTrustCommandWithoutShortcut() throws {
        let item = try trustMenuItem()
        #expect(item.title == String(localized: "Trust Folder…"))
        #expect(item.keyEquivalent.isEmpty)
        #expect(item.target == nil)
    }

    /// 「ファイル」メニューの切り替えの項目は、制限モード（未確認を含む）のときだけ有効になる。
    @Test func trustMenuItemIsEnabledOnlyInRestrictedMode() async throws {
        defer { await closeAll() }
        prompter.canPresentSheet = false
        let item = try trustMenuItem()
        let folder = try makeFolder()
        let controller = try await manager.openWorkspace(at: folder)
        let window = try #require(controller.window)

        // ワークスペースのウィンドウのコントローラがレスポンダチェーンで受ける
        #expect(target(for: #selector(WorkspaceWindowController.trustWorkspace(_:)), in: window) === controller)

        #expect(controller.session.trust == .undetermined)
        #expect(try validate(item, in: window))

        try await controller.session.decideTrust(.restricted)
        #expect(try validate(item, in: window))

        try await controller.session.decideTrust(.trusted)
        #expect(try validate(item, in: window) == false)
    }

    @Test func trustMenuItemIsDisabledWithAssumedTrust() async throws {
        let manager = makeManager(policy: .assumeTrusted)
        defer { await closeAll(manager) }
        let controller = try await manager.openWorkspace(at: try makeFolder())
        let window = try #require(controller.window)

        #expect(try validate(trustMenuItem(), in: window) == false)
    }

    /// 制限モードの表示とメニューの項目は、確認してから信頼済みにする。表示は消える。
    @Test func trustCommandConfirmsThenTrusts() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Restricted")
        try await store.record(.restricted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)
        #expect(try isIndicatorVisible(controller))

        controller.trustWorkspace(nil)
        #expect(controller.isPresentingTrustPrompt)
        #expect(try validate(trustMenuItem(), in: try #require(controller.window)) == false)
        await waitUntil { controller.session.isTrusted }

        #expect(prompter.confirmationRequests == ["Restricted"])
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == .trusted)
        await waitUntil { (try? self.isIndicatorVisible(controller)) == false }
        #expect(try !isIndicatorVisible(controller))
        #expect(!controller.isPresentingTrustPrompt)
    }

    @Test func cancellingTrustConfirmationKeepsRestrictedMode() async throws {
        defer { await closeAll() }
        prompter.confirmationAnswer = false
        let folder = try makeFolder()
        try await store.record(.restricted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)

        controller.trustWorkspace(nil)
        await waitUntil { !controller.isPresentingTrustPrompt }

        #expect(prompter.confirmationRequests.count == 1)
        #expect(controller.session.trust == .restricted)
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == .restricted)
        #expect(try isIndicatorVisible(controller))
    }

    // MARK: - 信頼の取り消し（T34）

    @Test func fileMenuHasRevokeCommandAfterTrustCommand() throws {
        let fileMenu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[1].submenu)
        let trustIndex = try #require(fileMenu.items.firstIndex { $0.action == #selector(WorkspaceWindowController.trustWorkspace(_:)) })
        // 同じメニューの中で探す（`revokeMenuItem()` は別に組み立てたメニューの項目を返す）
        let item = try #require(fileMenu.items.first { $0.action == #selector(WorkspaceWindowController.revokeWorkspaceTrust(_:)) })
        #expect(fileMenu.items[trustIndex + 1] === item)
        #expect(item.title == String(localized: "Revoke Folder Trust…"))
        #expect(item.keyEquivalent.isEmpty)
        #expect(item.target == nil)
    }

    /// 取り消しの項目は信頼済みのときだけ有効。「フォルダを信頼…」とは片方だけが有効になる
    @Test func revokeMenuItemIsEnabledOnlyWhenTrusted() async throws {
        defer { await closeAll() }
        prompter.canPresentSheet = false
        let controller = try await manager.openWorkspace(at: try makeFolder())
        let window = try #require(controller.window)
        #expect(target(for: #selector(WorkspaceWindowController.revokeWorkspaceTrust(_:)), in: window) === controller)

        for decision in [TrustDecision?.none, .restricted, .trusted] {
            if let decision {
                try await controller.session.decideTrust(decision)
            }
            let trusted = decision == .trusted
            #expect(try validate(revokeMenuItem(), in: window) == trusted)
            #expect(try validate(trustMenuItem(), in: window) == !trusted)
        }
    }

    /// 確認してから取り消す。記録が消え、制限モードの表示が出て、リポジトリの状態は制限モードになる
    @Test func revokeCommandConfirmsThenRestricts() async throws {
        defer { await closeAll() }
        let folder = try makeFolder("Trusted")
        try await store.record(.trusted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)
        #expect(controller.session.isTrusted)
        #expect(try !isIndicatorVisible(controller))

        controller.revokeWorkspaceTrust(nil)
        #expect(controller.isPresentingTrustPrompt)
        #expect(try validate(revokeMenuItem(), in: try #require(controller.window)) == false)
        await waitUntil { !controller.session.isTrusted }

        #expect(prompter.revokeRequests == ["Trusted"])
        #expect(controller.session.trust == .restricted)
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == nil)
        await waitUntil { (try? self.isIndicatorVisible(controller)) == true }
        #expect(try isIndicatorVisible(controller))
        await waitUntil {
            if case .restricted = controller.session.repository.state { true } else { false }
        }
        if case .restricted = controller.session.repository.state {} else {
            Issue.record("リポジトリの状態が制限モードでない: \(controller.session.repository.state)")
        }
        #expect(!controller.isPresentingTrustPrompt)
    }

    @Test func cancellingRevokeKeepsTrust() async throws {
        defer { await closeAll() }
        prompter.revokeAnswer = false
        let folder = try makeFolder()
        try await store.record(.trusted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)

        controller.revokeWorkspaceTrust(nil)
        await waitUntil { !controller.isPresentingTrustPrompt }

        #expect(prompter.revokeRequests.count == 1)
        #expect(controller.session.isTrusted)
        #expect(await store.decision(for: try WorkspaceID(folder: folder)) == .trusted)
    }

    /// 取り消しの確認は「キャンセル」が既定（Return）。取り消しは既定にしない（言語によらずキーを明示する）
    @Test func revokeAlertDefaultsToCancel() {
        let alert = WorkspaceTrustAlert.makeRevokeAlert(folderName: "Project")

        #expect(alert.messageText.contains("Project"))
        #expect(!alert.informativeText.isEmpty)
        #expect(alert.buttons.map(\.title) == [String(localized: "Cancel"), String(localized: "Revoke Trust")])
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].keyEquivalent.isEmpty)
        #expect(alert.buttons[1].hasDestructiveAction)
        #expect(alert.buttons.map { $0.accessibilityIdentifier() } == [
            WorkspaceTrustAlert.ButtonIdentifier.revokeCancel, WorkspaceTrustAlert.ButtonIdentifier.revoke,
        ])
    }

    // MARK: - 制限モードの表示

    @Test func restrictedModeIndicatorIsLabeledAndSendsTrustCommand() async throws {
        defer { await closeAll() }
        let folder = try makeFolder()
        try await store.record(.restricted, for: try WorkspaceID(folder: folder))
        let controller = try await manager.openWorkspace(at: folder)
        let item = try #require(controller.toolbar.restrictedModeItem)
        let button = try #require(item.view as? NSButton)

        #expect(controller.toolbar.statusItemIdentifiers.last == WorkspaceToolbar.restrictedModeItemIdentifier)
        // 色だけに頼らず、記号と文字で示す
        #expect(button.title == String(localized: "Restricted Mode"))
        #expect(button.image != nil)
        #expect(button.accessibilityLabel() == String(localized: "Restricted Mode"))
        #expect(button.accessibilityIdentifier() == WorkspaceToolbar.restrictedModeAccessibilityIdentifier)
        #expect(button.toolTip?.isEmpty == false)
        // メニューの項目と同じセレクタをレスポンダチェーンへ送る
        #expect(button.action == (try trustMenuItem()).action)
        #expect(button.target == nil)
        #expect(item.menuFormRepresentation?.action == button.action)
    }

    // MARK: - DEBUG の起動引数（すべて信頼済み）

    @Test func assumedTrustNeitherAsksNorRecords() async throws {
        let manager = makeManager(policy: .assumeTrusted)
        defer { await closeAll(manager) }
        let folder = try makeFolder()

        let controller = try await manager.openWorkspace(at: folder)

        #expect(controller.session.isTrusted)
        #expect(prompter.decisionRequests.isEmpty)
        #expect(!controller.isPresentingTrustPrompt)
        #expect(!controller.needsTrustDecision)
        #expect(try !isIndicatorVisible(controller))
        #expect(!FileManager.default.fileExists(atPath: storage.trustFileURL.path(percentEncoded: false)))
    }

    // MARK: - 確認のアラート

    /// 初めて開くときの確認は、制限モードが既定（Return）。信頼するには明示的に選ぶ。Esc に当たるボタンはない。
    @Test func decisionAlertDefaultsToRestrictedMode() throws {
        let alert = WorkspaceTrustAlert.makeDecisionAlert(folderName: "Project")

        #expect(alert.messageText.contains("Project"))
        #expect(alert.informativeText.contains(WorkspaceTrustAlert.trustConsequences))
        #expect(alert.informativeText.contains(WorkspaceTrustAlert.restrictedModeExplanation))
        #expect(alert.buttons.map(\.title) == [String(localized: "Open in Restricted Mode"), String(localized: "Trust")])
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].keyEquivalent.isEmpty)
        #expect(!alert.buttons.contains { $0.keyEquivalent == "\u{1b}" })
        #expect(alert.buttons.map { $0.accessibilityIdentifier() } == [
            WorkspaceTrustAlert.ButtonIdentifier.restrictedMode, WorkspaceTrustAlert.ButtonIdentifier.trust,
        ])
    }

    @Test func decisionAlertResponseMapping() {
        #expect(WorkspaceTrustAlert.decision(for: .alertFirstButtonReturn) == .restricted)
        #expect(WorkspaceTrustAlert.decision(for: .alertSecondButtonReturn) == .trusted)
        #expect(WorkspaceTrustAlert.decision(for: .abort) == nil)
        #expect(WorkspaceTrustAlert.decision(for: .stop) == nil)
        #expect(WorkspaceTrustAlert.decision(for: .cancel) == nil)
    }

    /// 信頼済みに切り替える前の確認は、ユーザーが求めた操作なので「信頼する」が既定、「キャンセル」が Esc。
    @Test func confirmationAlertDefaultsToTrustAndCancelsWithEscape() {
        let alert = WorkspaceTrustAlert.makeConfirmationAlert(folderName: "Project")

        #expect(alert.messageText.contains("Project"))
        #expect(alert.informativeText == WorkspaceTrustAlert.trustConsequences)
        #expect(alert.buttons.map(\.title) == [String(localized: "Trust"), String(localized: "Cancel")])
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].keyEquivalent == "\u{1b}")
        #expect(alert.buttons.map { $0.accessibilityIdentifier() } == [
            WorkspaceTrustAlert.ButtonIdentifier.confirmTrust, WorkspaceTrustAlert.ButtonIdentifier.cancel,
        ])
    }

    /// 画面に出ていないウィンドウには、確認のシートを出さない（ユニットテストのウィンドウで確認が出ない）。
    @Test func alertIsNotPresentedOnHiddenWindow() async throws {
        let manager = makeManager(policy: .assumeTrusted)
        defer { await closeAll(manager) }
        let controller = try await manager.openWorkspace(at: try makeFolder())
        let window = try #require(controller.window)

        #expect(!window.isVisible)
        #expect(!WorkspaceTrustAlert().canPresent(on: window))
    }
}
