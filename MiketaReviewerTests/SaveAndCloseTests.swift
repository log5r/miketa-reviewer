import AppKit
import DiffCore
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 保存、閉じるときの確認、終了の前の確認（T12。仕様 ED-01、ED-05、ED-09、NFR-05。設計書 2.2、2.3）。
/// ウィンドウは作るが画面には出さず、確認は偽物が答える
@MainActor
final class SaveAndCloseTests {
    private let fixture: SaveAndCloseFixture
    private var prompter: FakeUnsavedChangesPrompter { fixture.prompter }

    init() throws {
        fixture = try SaveAndCloseFixture()
    }

    // MARK: - 保存

    /// ⌘S で選択中の文書がディスクに書かれ、未保存の表示（ウィンドウの isDocumentEdited）が消える
    @Test func saveWritesTheSelectedDocument() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "one\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        try await waitUntil { controller.window?.isDocumentEdited == true }
        #expect(controller.canSaveSelectedDocument)

        #expect(await controller.save(document))

        #expect(try fixture.diskText(of: "a.txt", in: controller) == "xone\n")
        #expect(!document.hasUnsavedChanges)
        try await waitUntil { controller.window?.isDocumentEdited == false }
        #expect(prompter.events.isEmpty)
    }

    /// すべてを保存はそのウィンドウの未保存の文書をすべて書き、失敗した文書をシートで知らせる
    @Test func saveAllSavesEveryUnsavedDocumentAndReportsFailures() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n", "c.txt": "c\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("b.txt", in: controller)
        let c = await fixture.open("c.txt", in: controller)
        try fixture.edit(a)
        try fixture.edit(b)
        #expect(controller.hasUnsavedDocuments)
        // b はディスク上で変えられている（上書きしない）
        try Data("changed elsewhere\n".utf8).write(to: fixture.url(of: "b.txt", in: controller))

        #expect(await controller.saveAll() == false)

        #expect(try fixture.diskText(of: "a.txt", in: controller) == "xa\n")
        #expect(try fixture.diskText(of: "b.txt", in: controller) == "changed elsewhere\n")
        #expect(!a.hasUnsavedChanges && b.hasUnsavedChanges && !c.hasUnsavedChanges)
        #expect(prompter.failures == [ErrorPresenter.content(forSaving: "b.txt", result: .conflict)])
    }

    /// 元のエンコーディングで表せない文字: 選ぶまで書かず、「UTF-8 で保存」なら UTF-8 で書く。キャンセルは失敗として知らせない
    @Test func unrepresentableCharactersAskBeforeSavingAsUTF8() async throws {
        defer { await fixture.tearDown() }
        let shiftJIS: [UInt8] = [0x82, 0xA0, 0x0A]   // あ LF
        let controller = try await fixture.openWorkspace("Project", files: ["sjis.txt": Data(shiftJIS)])
        let document = await fixture.open("sjis.txt", in: controller)
        try fixture.edit(document, inserting: "😀")

        prompter.saveAsUTF8Answers = [false]
        #expect(await controller.save(document) == false)
        #expect(try Data(contentsOf: fixture.url(of: "sjis.txt", in: controller)) == Data(shiftJIS))
        #expect(prompter.events == [.saveAsUTF8("sjis.txt", .shiftJIS)])
        #expect(document.hasUnsavedChanges)

        prompter.saveAsUTF8Answers = [true]
        #expect(await controller.save(document))
        #expect(try fixture.diskText(of: "sjis.txt", in: controller) == "😀あ\n")
        #expect(document.textDocument?.format == .utf8)
        #expect(prompter.failures.isEmpty)
    }

    /// 保存のコマンドは、選択中のタブがテキストのときだけ有効。すべてを保存は未保存の文書があるときだけ
    @Test func saveCommandsAreValidatedByState() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let save = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.saveDocument(_:)), keyEquivalent: "")
        let saveAll = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.saveAllEditorDocuments(_:)), keyEquivalent: "")
        #expect(!controller.validateMenuItem(save))
        #expect(!controller.validateMenuItem(saveAll))

        let document = await fixture.open("a.txt", in: controller)
        #expect(controller.validateMenuItem(save))
        #expect(!controller.validateMenuItem(saveAll))
        try fixture.edit(document)
        #expect(controller.validateMenuItem(saveAll))
    }

    // MARK: - タブを閉じる

    /// 未保存でなければ確かめずに閉じる
    @Test func closingACleanTabDoesNotAsk() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)

        #expect(await controller.closeEditorTabAfterReview(document))

        #expect(controller.session.documents.documents.isEmpty)
        #expect(prompter.events.isEmpty)
    }

    /// 未保存のタブ: キャンセルなら閉じない、保存しないなら書かずに閉じる、保存なら書いてから閉じる
    @Test(arguments: [UnsavedChangesDecision.cancel, .dontSave, .save])
    func closingAnUnsavedTabAsks(decision: UnsavedChangesDecision) async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n"])
        let a = await fixture.open("a.txt", in: controller)
        await fixture.open("b.txt", in: controller)
        try fixture.edit(a)
        prompter.saveChangesAnswers = [decision]

        let closed = await controller.closeEditorTabAfterReview(a)

        #expect(prompter.events == [.saveChanges("a.txt")])
        // 尋ねる前にそのタブを選ぶ
        #expect(closed == (decision != .cancel))
        #expect(controller.session.documents.documents.contains { $0 === a } == (decision == .cancel))
        #expect(try fixture.diskText(of: "a.txt", in: controller) == (decision == .save ? "xa\n" : "a\n"))
        if decision == .cancel {
            #expect(controller.session.documents.selected === a)
            #expect(a.hasUnsavedChanges)
        }
    }

    /// 確認の後にタブを閉じると、そのタブの後ろの作業（シンタックスハイライト。T17）も止まる
    @Test func closingAfterReviewStopsBackgroundWork() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.swift": "let a = 1\n"])
        let document = await fixture.open("a.swift", in: controller)
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        _ = documentController.view
        documentController.applyModelChanges()
        let highlight = try #require(documentController.highlightController)
        try fixture.edit(document)
        prompter.saveChangesAnswers = [.dontSave]

        #expect(await controller.closeEditorTabAfterReview(document))

        try await waitUntil { highlight.isStopped }
        #expect(controller.editorTabs.documentViewController(for: document) == nil)
    }

    /// 「保存」で保存に失敗したら閉じず、失敗を知らせる
    @Test func closingATabKeepsItWhenSavingFails() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        try FileManager.default.removeItem(at: fixture.url(of: "a.txt", in: controller))
        prompter.saveChangesAnswers = [.save]

        #expect(await controller.closeEditorTabAfterReview(document) == false)

        #expect(controller.session.documents.documents.contains { $0 === document })
        #expect(document.hasUnsavedChanges)
        #expect(prompter.failures == [ErrorPresenter.content(forSaving: "a.txt", result: .missing)])
        // 作り直さない
        #expect(!FileManager.default.fileExists(atPath: fixture.url(of: "a.txt", in: controller).path(percentEncoded: false)))
    }

    /// 「保存しない」を選んだ後に内容が変わっていたら、黙って閉じずにもう一度確かめる
    @Test func editAfterDontSaveIsAskedAgain() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        var edits = 0
        prompter.onAskToSaveChanges = { _ in
            // 1 回目の確認の間に編集が入る
            guard edits == 0 else { return }
            edits += 1
            document.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "y")
        }
        prompter.saveChangesAnswers = [.dontSave, .cancel]

        #expect(await controller.closeEditorTabAfterReview(document) == false)

        #expect(prompter.events == [.saveChanges("a.txt"), .saveChanges("a.txt")])
        #expect(controller.session.documents.documents.contains { $0 === document })
    }

    /// ⌘W（選択中のタブを閉じる）と、閉じる流れの最中の重ねた要求
    @Test func closeSelectedTabRunsTheCloseFlowOnce() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        prompter.saveChangesAnswers = [.dontSave]

        controller.closeSelectedEditorTab()
        // 流れの最中に重ねて求めても、確認は 1 回だけ
        controller.closeEditorTab(document)
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.saveChanges("a.txt")])
        #expect(controller.session.documents.documents.isEmpty)
    }

    /// タブの閉じるボタン（タブバー）は、閉じる流れ（未保存の確認）を通る
    @Test func tabCloseButtonGoesThroughTheCloseFlow() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        controller.editorTabs.applyModelChanges()
        let tab = try #require(controller.editorTabs.tabBar.tabView(for: ObjectIdentifier(document)))

        tab.closeButton.performClick(nil)
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.saveChanges("a.txt")])
        #expect(controller.session.documents.documents.contains { $0 === document })
    }

    // MARK: - ウィンドウを閉じる

    @Test func closingWithDraftsOffersToReturnBeforeDiscarding() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a"])
        let comments = controller.session.reviewComments
        for body in ["First", "Second"] {
            comments.add(source: .editor(WorkspacePath("a.txt")!), side: .new, lines: 0...0, excerpt: ["a"], body: body)
        }
        let window = try #require(controller.window)
        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value
        #expect(prompter.events == [.discardDrafts(2)])
        #expect(comments.drafts.count == 2)
        #expect(fixture.manager.windowControllers.contains { $0 === controller })

        fixture.manager.beginTerminationReview()
        #expect(!(await fixture.manager.reviewUnsavedChangesBeforeTermination()))
        fixture.manager.endTerminationReview()
        #expect(comments.drafts.count == 2)

        prompter.discardDraftsAnswer = true
        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value
        #expect(!fixture.manager.windowControllers.contains { $0 === controller })
    }

    /// 未保存の文書がなければ、すぐ閉じる
    @Test func cleanWindowClosesImmediately() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        await fixture.open("a.txt", in: controller)
        let window = try #require(controller.window)

        #expect(controller.windowShouldClose(window))
        #expect(prompter.events.isEmpty)
    }

    /// 未保存の文書が 1 つ: 文書 1 つの確認を出し、「保存しない」なら閉じる
    @Test func windowWithOneUnsavedDocumentAsksOnce() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        let window = try #require(controller.window)
        prompter.saveChangesAnswers = [.dontSave]

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.saveChanges("a.txt")])
        #expect(!fixture.manager.windowControllers.contains { $0 === controller })
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
    }

    /// 未保存の文書が 2 つ以上: キャンセルなら閉じない
    @Test func windowReviewCancelKeepsTheWindow() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n"])
        try fixture.edit(await fixture.open("a.txt", in: controller))
        try fixture.edit(await fixture.open("b.txt", in: controller))
        let window = try #require(controller.window)
        prompter.reviewAnswers = [.cancel]

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.review(count: 2, reason: .closingWindow, onWindow: true)])
        #expect(fixture.manager.windowControllers.contains { $0 === controller })
        #expect(!controller.isReviewingUnsavedChanges)
    }

    /// 未保存の文書が 2 つ以上: 「変更内容を破棄」なら文書ごとに尋ねずに閉じる
    @Test func windowReviewDiscardClosesWithoutSaving() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n"])
        try fixture.edit(await fixture.open("a.txt", in: controller))
        try fixture.edit(await fixture.open("b.txt", in: controller))
        let window = try #require(controller.window)
        prompter.reviewAnswers = [.discard]

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.review(count: 2, reason: .closingWindow, onWindow: true)])
        #expect(!fixture.manager.windowControllers.contains { $0 === controller })
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
        #expect(try fixture.diskText(of: "b.txt", in: controller) == "b\n")
    }

    /// 「変更内容を確認…」なら、タブの並び順に文書ごとに確かめる。途中のキャンセルで流れ全体をやめる
    @Test func windowReviewAsksEachDocumentInOrder() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n", "c.txt": "c\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("b.txt", in: controller)
        let c = await fixture.open("c.txt", in: controller)
        try fixture.edit(a)
        try fixture.edit(b)
        try fixture.edit(c)
        let window = try #require(controller.window)
        prompter.reviewAnswers = [.review]
        prompter.saveChangesAnswers = [.save, .dontSave, .cancel]

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(prompter.events == [
            .review(count: 3, reason: .closingWindow, onWindow: true),
            .saveChanges("a.txt"), .saveChanges("b.txt"), .saveChanges("c.txt"),
        ])
        #expect(fixture.manager.windowControllers.contains { $0 === controller })
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "xa\n")
        #expect(controller.session.documents.selected === c)
        // 保存しなかった文書の変更はエディタに残る
        #expect(b.hasUnsavedChanges && c.hasUnsavedChanges)
    }

    /// 閉じる確認の後に新しく未保存になった文書があれば、閉じずにもう一度確かめる
    @Test func windowReviewRechecksAfterTheFlow() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("b.txt", in: controller)
        try fixture.edit(a)
        prompter.onAskToSaveChanges = { name in
            // a の確認の間に b が編集される
            if name == "a.txt", !b.hasUnsavedChanges {
                b.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "y")
            }
        }
        prompter.saveChangesAnswers = [.dontSave, .cancel]
        let window = try #require(controller.window)

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.saveChanges("a.txt"), .saveChanges("b.txt")])
        #expect(fixture.manager.windowControllers.contains { $0 === controller })
    }

    // MARK: - 終了

    /// 未保存の文書がなければ確かめずに終了する
    @Test func terminationWithoutUnsavedDocumentsProceeds() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        await fixture.open("a.txt", in: controller)

        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination())
        #expect(prompter.events.isEmpty)
    }

    /// 未保存の文書が 1 つなら、そのウィンドウを前に出して文書 1 つの確認だけを出す（キャンセルで終了しない）
    @Test(arguments: [UnsavedChangesDecision.cancel, .dontSave, .save])
    func terminationWithOneUnsavedDocument(decision: UnsavedChangesDecision) async throws {
        defer { await fixture.tearDown() }
        let first = try await fixture.openWorkspace("One", texts: ["a.txt": "a\n"])
        let second = try await fixture.openWorkspace("Two", texts: ["b.txt": "b\n"])
        await fixture.open("a.txt", in: first)
        try fixture.edit(await fixture.open("b.txt", in: second))
        prompter.saveChangesAnswers = [decision]
        let presentedBefore = fixture.presented.count

        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination() == (decision != .cancel))

        #expect(prompter.events == [.saveChanges("b.txt")])
        #expect(fixture.presented.dropFirst(presentedBefore).map(ObjectIdentifier.init) == [ObjectIdentifier(second)])
        #expect(try fixture.diskText(of: "b.txt", in: second) == (decision == .save ? "xb\n" : "b\n"))
    }

    /// 複数のウィンドウで 2 つ以上: アプリのモーダルで確認し、「変更内容を確認…」ならウィンドウを開いた順に確かめる
    @Test func terminationReviewsEachWindowInOrder() async throws {
        defer { await fixture.tearDown() }
        let first = try await fixture.openWorkspace("One", texts: ["a.txt": "a\n"])
        let second = try await fixture.openWorkspace("Two", texts: ["b.txt": "b\n"])
        try fixture.edit(await fixture.open("a.txt", in: first))
        try fixture.edit(await fixture.open("b.txt", in: second))
        prompter.reviewAnswers = [.review]
        prompter.saveChangesAnswers = [.save, .save]

        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination())

        #expect(prompter.events == [
            .review(count: 2, reason: .quitting, onWindow: false),
            .saveChanges("a.txt"), .saveChanges("b.txt"),
        ])
        #expect(try fixture.diskText(of: "a.txt", in: first) == "xa\n")
        #expect(try fixture.diskText(of: "b.txt", in: second) == "xb\n")
    }

    /// 2 つ目のウィンドウでキャンセルしたら終了しない。キャンセルと「変更内容を破棄」
    @Test func terminationStopsOnCancelInAnyWindow() async throws {
        defer { await fixture.tearDown() }
        let first = try await fixture.openWorkspace("One", texts: ["a.txt": "a\n"])
        let second = try await fixture.openWorkspace("Two", texts: ["b.txt": "b\n"])
        try fixture.edit(await fixture.open("a.txt", in: first))
        try fixture.edit(await fixture.open("b.txt", in: second))

        // 終了を求めるたびに、前の流れの「保存しない」を消してから確かめる（AppDelegate と同じ）
        fixture.manager.beginTerminationReview()
        prompter.reviewAnswers = [.review]
        prompter.saveChangesAnswers = [.dontSave, .cancel]
        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination() == false)

        fixture.manager.beginTerminationReview()
        prompter.reviewAnswers = [.cancel]
        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination() == false)

        fixture.manager.beginTerminationReview()
        prompter.reviewAnswers = [.discard]
        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination())
        #expect(!fixture.manager.hasUnreviewedChangesBeforeTermination)
        #expect(try fixture.diskText(of: "a.txt", in: first) == "a\n")
        #expect(prompter.events.filter { if case .review = $0 { true } else { false } }.count == 3)
    }

    /// 保存に失敗したら終了しない
    @Test func terminationStopsWhenSavingFails() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        try Data("changed elsewhere\n".utf8).write(to: fixture.url(of: "a.txt", in: controller))
        prompter.saveChangesAnswers = [.save]

        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination() == false)

        #expect(prompter.failures == [ErrorPresenter.content(forSaving: "a.txt", result: .conflict)])
        #expect(document.hasUnsavedChanges)
    }

    /// ウィンドウを閉じる確認の最中に終了を求められたら、確認を重ねずに終了をやめる
    @Test func terminationIsCancelledWhileAWindowIsReviewing() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        try fixture.edit(await fixture.open("a.txt", in: controller))
        var terminationResult: Bool?
        // 確認のシートを出している間に終了が求められる
        prompter.onAskToSaveChanges = { [fixture] _ in
            terminationResult = await fixture.manager.reviewUnsavedChangesBeforeTermination()
        }
        prompter.saveChangesAnswers = [.cancel]
        let window = try #require(controller.window)

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value

        #expect(terminationResult == false)
        #expect(prompter.events == [.saveChanges("a.txt")])
    }

    // MARK: - 終了を許す直前の確かめ（設計書 2.2）

    /// アプリと同じ段階の終了の流れ。状態の保存の段階で `duringStateSaving` を呼ぶ（確認の後の編集を模す）
    private func makeTerminationFlow(duringStateSaving: @escaping @MainActor () -> Void) -> TerminationFlow {
        let manager = fixture.manager
        return TerminationFlow(
            steps: [
                TerminationFlow.reviewUnsavedChangesStep { await manager.reviewUnsavedChangesBeforeTermination() },
                TerminationFlow.savingStep {
                    duringStateSaving()
                    await manager.saveAllWorkspaceStates()
                },
            ],
            isReadyToTerminate: { !manager.hasUnreviewedChangesBeforeTermination }
        )
    }

    /// 確認で「保存しない」を選んだ後、状態の保存を待つ間に編集されたら、終了を許さずに確認からやり直す
    @Test(arguments: [UnsavedChangesDecision.cancel, .dontSave])
    func editDuringStateSavingIsReviewedBeforeTerminating(secondAnswer: UnsavedChangesDecision) async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        try fixture.edit(document)
        prompter.saveChangesAnswers = [.dontSave, secondAnswer]
        var edits = 0
        let flow = makeTerminationFlow {
            guard edits == 0 else { return }
            edits += 1
            document.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "y")
        }
        fixture.manager.beginTerminationReview()

        let terminates = await flow.run()

        #expect(terminates == (secondAnswer == .dontSave))
        #expect(prompter.events == [.saveChanges("a.txt"), .saveChanges("a.txt")])
    }

    /// 2 つ以上のときの「変更内容を破棄」の後に、1 つだけ編集されたら、その文書だけを尋ね直す
    @Test func editAfterDiscardingAllIsReviewedAgain() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("b.txt", in: controller)
        try fixture.edit(a)
        try fixture.edit(b)
        prompter.reviewAnswers = [.discard]
        prompter.saveChangesAnswers = [.save]
        var edits = 0
        let flow = makeTerminationFlow {
            guard edits == 0 else { return }
            edits += 1
            b.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "y")
        }
        fixture.manager.beginTerminationReview()

        #expect(await flow.run())

        #expect(prompter.events == [.review(count: 2, reason: .quitting, onWindow: false), .saveChanges("b.txt")])
        #expect(try fixture.diskText(of: "b.txt", in: controller) == "yxb\n")
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
    }

    /// 最後の確かめは、「保存しない」を選んだ後に変わっていない文書を数えない。終了の流れを始め直すと、また数える
    @Test func readinessCheckCountsOnlyUnreviewedChanges() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let document = await fixture.open("a.txt", in: controller)
        let manager = fixture.manager
        manager.beginTerminationReview()
        #expect(!manager.hasUnreviewedChangesBeforeTermination)
        try fixture.edit(document)
        #expect(manager.hasUnreviewedChangesBeforeTermination)

        prompter.saveChangesAnswers = [.dontSave]
        #expect(await manager.reviewUnsavedChangesBeforeTermination())
        #expect(!manager.hasUnreviewedChangesBeforeTermination)

        document.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "y")
        #expect(manager.hasUnreviewedChangesBeforeTermination)

        prompter.saveChangesAnswers = [.dontSave]
        #expect(await manager.reviewUnsavedChangesBeforeTermination())
        #expect(!manager.hasUnreviewedChangesBeforeTermination)
        // 新しい終了の流れでは、前の「保存しない」を引き継がない
        manager.beginTerminationReview()
        #expect(manager.hasUnreviewedChangesBeforeTermination)
    }

    // MARK: - ⌘W の対象（設計書 2.3）

    @Test func commandWClosesTheSelectedTabOrTheWindow() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let window = try #require(controller.window)

        // タブがなければウィンドウを閉じる
        let empty = CloseCommandTarget(keyWindow: window)
        guard case .window(let target) = empty else {
            Issue.record("タブがないのにウィンドウが対象でない")
            return
        }
        #expect(target === window)
        #expect(empty.menuItemTitle == CloseCommandTitles.closeWindow)
        #expect(empty.isEnabled)
        // ⌘W が「ウインドウを閉じる」の間は、⇧⌘W の項目（同じ名前）を隠す
        let closeTabItem = NSMenuItem(title: "", action: #selector(AppDelegate.closeTabOrWindow(_:)), keyEquivalent: "w")
        let closeWindowItem = NSMenuItem(title: CloseCommandTitles.closeWindow, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        #expect(empty.apply(toCloseTabOrWindowItem: closeTabItem, closeWindowItem: closeWindowItem))
        #expect(closeTabItem.title == CloseCommandTitles.closeWindow)
        #expect(closeWindowItem.isHidden)

        // タブがあれば選択中のタブを閉じる
        await fixture.open("a.txt", in: controller)
        let withTab = CloseCommandTarget(keyWindow: window)
        guard case .tab(let tabController) = withTab else {
            Issue.record("タブがあるのにタブが対象でない")
            return
        }
        #expect(tabController === controller)
        #expect(withTab.menuItemTitle == CloseCommandTitles.closeTab)
        #expect(withTab.isEnabled)
        // タブがあれば「ウインドウを閉じる ⇧⌘W」と「タブを閉じる ⌘W」の 2 つを出す
        #expect(withTab.apply(toCloseTabOrWindowItem: closeTabItem, closeWindowItem: closeWindowItem))
        #expect(closeTabItem.title == CloseCommandTitles.closeTab)
        #expect(!closeWindowItem.isHidden)
    }

    /// ワークスペースでないウィンドウ（ウェルカムなど）では「ウインドウを閉じる」。閉じられないウィンドウとキーウィンドウがないときは無効
    @Test func commandWInOtherWindows() {
        let closable = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        closable.isReleasedWhenClosed = false
        let target = CloseCommandTarget(keyWindow: closable)
        #expect(target.menuItemTitle == CloseCommandTitles.closeWindow)
        #expect(target.isEnabled)

        let fixed = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        fixed.isReleasedWhenClosed = false
        #expect(!CloseCommandTarget(keyWindow: fixed).isEnabled)

        let none = CloseCommandTarget(keyWindow: nil)
        #expect(!none.isEnabled)
        #expect(none.menuItemTitle == CloseCommandTitles.closeWindow)
        #expect(none.hidesCloseWindowItem)
        #expect(target.hidesCloseWindowItem)
    }
}
