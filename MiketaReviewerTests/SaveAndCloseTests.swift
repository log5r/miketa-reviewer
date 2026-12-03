import AppKit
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

        prompter.reviewAnswers = [.review]
        prompter.saveChangesAnswers = [.dontSave, .cancel]
        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination() == false)

        prompter.reviewAnswers = [.cancel]
        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination() == false)

        prompter.reviewAnswers = [.discard]
        #expect(await fixture.manager.reviewUnsavedChangesBeforeTermination())
        #expect(try fixture.diskText(of: "a.txt", in: first) == "a\n")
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
    }
}
