import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 外部変更の反映（バナー、タブ、選択とスクロールの位置）。仕様 ED-04、FT-04。設計書 2.3、8.1。画面には出さない。
///
/// セッションは監視しないので、ディスクを書き換えた後の変化は `deliver` で文書の一覧に直接渡し、照合を待つ（時刻に依らない）。
@MainActor
final class ExternalChangesTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "ExternalChangesTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private func makeFixture(_ files: [String: Data]) throws -> EditorTabsFixture {
        let fixture = try EditorTabsFixture(files: files, in: temporaryDirectory)
        fixtures.append(fixture)
        return fixture
    }

    private func makeFixture(_ files: [String: String]) throws -> EditorTabsFixture {
        try makeFixture(files.mapValues { Data($0.utf8) })
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// ディスクを書き換える
    private func write(_ text: String, to path: String, in fixture: EditorTabsFixture) throws {
        try EditorTabsFixture.write(Data(text.utf8), to: path, in: fixture.folder)
    }

    private func remove(_ path: String, in fixture: EditorTabsFixture) throws {
        try FileManager.default.removeItem(at: fixture.folder.appending(path: path, directoryHint: .notDirectory))
    }

    /// 監視の変化を渡して照合を待ち、画面に写す
    private func deliver(_ paths: String..., to fixture: EditorTabsFixture) async {
        let events = paths.map { FileSystemEvent(path: path($0), scope: .item) }
        fixture.documents.workspaceDidChange(.workTree(WorkspaceChangeSet(events)))
        await fixture.documents.waitForPendingDiskChecks()
        await settle(fixture)
    }

    /// モデルを画面に写す（購読は非同期なので、テストでは直接呼ぶ）
    private func settle(_ fixture: EditorTabsFixture) async {
        await fixture.settle()
        for controller in fixture.tabs.documentViewControllers where controller.isViewLoaded {
            controller.applyDiskState()
        }
    }

    /// 選択とキーの入力を模した編集（NSTextView の編集として。アンドゥに積まれる）。テストでは実行ループがイベントの
    /// グループを閉じないので、イベントでまとめる設定を切り、入力 1 回を 1 つのグループにする（イベントの終わりを模す）
    private func type(_ text: String, at location: Int, in controller: DocumentViewController) throws {
        let textView = try #require(controller.editor?.textView)
        let undoManager = try #require(textView.undoManager)
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        textView.setSelectedRange(NSRange(location: location, length: 0))
        textView.insertText(text, replacementRange: NSRange(location: location, length: 0))
        undoManager.endUndoGrouping()
        textView.breakUndoCoalescing()
    }

    // MARK: - 未変更の文書の読み直し（FT-04）

    /// 外で書き換えると、エディタの本文が変わる。同じ文書とエディタのまま、選択と見ている行を保つ
    @Test func cleanDocumentIsReloadedKeepingSelectionAndScroll() async throws {
        defer { tearDown() }
        let text = (0..<400).map { "line \($0)\n" }.joined()
        let fixture = try makeFixture(["long.txt": text])
        let document = await fixture.open("long.txt", .pinned)
        let controller = try fixture.controller(for: document)
        controller.view.layoutSubtreeIfNeeded()
        let editor = try #require(controller.editor)
        let textDocument = try #require(document.textDocument)
        let lineIndex = textDocument.lineIndex
        let selection = NSRange(location: lineIndex.lineStart(300) + 2, length: 3)
        editor.textView.setSelectedRange(selection)
        editor.textView.scrollRangeToVisible(NSRange(location: lineIndex.lineStart(200), length: 0))
        let lineRect = try #require(editor.textView.engine.lineFragmentRect(forLine: 200))
        editor.contentView.scroll(to: NSPoint(x: 0, y: lineRect.minY))
        editor.reflectScrolledClipView(editor.contentView)
        let topBefore = editor.textView.engine.visibleCharacterRange().location
        #expect(textDocument.lineIndex.line(containing: topBefore) == 200)

        let inserted = (0..<10).map { "new \($0)\n" }.joined()
        try write(inserted + text, to: "long.txt", in: fixture)
        await deliver("long.txt", to: fixture)

        #expect(document.textDocument === textDocument)
        #expect(editor.textView.string == inserted + text)
        #expect(!document.hasUnsavedChanges)
        #expect(controller.banners.isEmpty)
        let shift = (inserted as NSString).length
        #expect(editor.textView.selectedRange() == NSRange(location: selection.location + shift, length: selection.length))
        let topAfter = editor.textView.engine.visibleCharacterRange().location
        #expect(textDocument.lineIndex.line(containing: topAfter) == 210)
    }

    /// 置き換えた範囲の前の位置はそのまま、後ろは増減の分ずらし、範囲の中は置き換えた後の範囲に収める
    @Test(arguments: [
        (2, 5..<8, 1, 2),
        (5, 5..<8, 1, 5),
        (6, 5..<8, 1, 6),
        (7, 5..<8, 1, 6),
        (8, 5..<8, 1, 6),
        (20, 5..<8, 1, 18),
        (20, 5..<5, 4, 24),
    ] as [(Int, Range<Int>, Int, Int)])
    func anchorLocationsAreAdjusted(location: Int, range: Range<Int>, newLength: Int, expected: Int) {
        #expect(EditorViewAnchor.adjustedLocation(location, replacing: range, withLength: newLength) == expected)
    }

    // MARK: - 衝突（ED-04）

    /// 編集中に外で書き換えると衝突のバナーが出る。閉じるボタンはなく、「自分の変更を保持」で消えて未保存のまま残る
    @Test func conflictShowsABannerAndKeepMyChangesResolvesIt() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "one\n"])
        let document = await fixture.open("a.txt", .pinned)
        let controller = try fixture.controller(for: document)
        try type("X", at: 0, in: controller)
        try write("agent\n", to: "a.txt", in: fixture)

        await deliver("a.txt", to: fixture)

        #expect(document.diskStatus == .conflict)
        let banner = try #require(controller.banners.first)
        #expect(controller.banners.map(\.kind) == [.diskConflict])
        #expect(banner.accessibilityIdentifier() == "disk-conflict-banner")
        #expect(!banner.isClosable)
        #expect(banner.actionButtons.map(\.title).last == DiffTabPresentation.compareTitle)
        #expect(banner.actionButtons.count == 3)
        #expect(controller.editor?.textView.string == "Xone\n")

        banner.actionButtons[0].performClick(nil)
        await controller.bannerActionTask?.value
        await settle(fixture)

        #expect(document.diskStatus == .present)
        #expect(controller.banners.isEmpty)
        #expect(document.hasUnsavedChanges)
        #expect(controller.editor?.textView.string == "Xone\n")
    }

    /// 「ディスクの内容を読み込む」はアンドゥできる。⌘Z で自分の変更に戻り、未保存になる（計画 8 章 B8）
    @Test func loadingTheDiskVersionCanBeUndone() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "one\ntwo\n"])
        let document = await fixture.open("a.txt", .pinned)
        let controller = try fixture.controller(for: document)
        try type("X", at: 4, in: controller)
        try write("one\nTWO\nthree\n", to: "a.txt", in: fixture)
        await deliver("a.txt", to: fixture)
        let banner = try #require(controller.banners.first { $0.kind == .diskConflict })

        banner.actionButtons[1].performClick(nil)
        await controller.bannerActionTask?.value
        await settle(fixture)

        let textView = try #require(controller.editor?.textView)
        #expect(textView.string == "one\nTWO\nthree\n")
        #expect(!document.hasUnsavedChanges)
        #expect(controller.banners.isEmpty)

        let undoManager = try #require(textView.undoManager)
        #expect(undoManager === document.textDocument?.undoManager)
        undoManager.undo()
        #expect(textView.string == "one\nXtwo\n")
        #expect(document.hasUnsavedChanges)
        undoManager.redo()
        #expect(textView.string == "one\nTWO\nthree\n")
        #expect(!document.hasUnsavedChanges)
    }

    /// 衝突のバナーの「比較する」で、ディスクの内容とエディタの内容の差分をディスクとの比較のタブで開く（T51。DF-19）。
    /// 衝突は解かない。エディタに戻って「ディスクの内容を読み込む」と、比較のタブは開いたまま「変更なし」になる
    @Test func compareFromTheConflictBannerOpensTheDiskComparison() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "one\ntwo\n"])
        let document = await fixture.open("a.txt", .pinned)
        let controller = try fixture.controller(for: document)
        try type("X", at: 4, in: controller)
        try write("one\nTWO\n", to: "a.txt", in: fixture)
        await deliver("a.txt", to: fixture)
        let banner = try #require(controller.banners.first { $0.kind == .diskConflict })

        banner.actionButtons[2].performClick(nil)
        await fixture.documents.waitForPendingDiskComparisons()
        fixture.tabs.applyModelChanges()

        let comparison = try #require(fixture.documents.diskComparisonDocument(at: path("a.txt")))
        #expect(fixture.documents.selected === comparison)
        #expect(document.diskStatus == .conflict)
        let diffTab = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = diffTab.view
        diffTab.applyModelChanges()
        let content = try #require(diffTab.diffViewController?.content)
        #expect(content.oldLines == ["one", "TWO"])
        #expect(content.newLines == ["one", "Xtwo"])

        fixture.documents.select(document)
        fixture.tabs.applyModelChanges()
        controller.reloadFromDisk()
        await controller.bannerActionTask?.value
        fixture.documents.select(comparison)
        await fixture.documents.waitForPendingDiskComparisons()
        fixture.tabs.applyModelChanges()
        diffTab.applyModelChanges()

        #expect(!comparison.isClosed)
        guard case .notice(let identical) = DiffTabPresentation.display(of: .loaded(DiffTabContent(body: .identical)), title: "a.txt") else {
            Issue.record("変更なしの案内を作れない")
            return
        }
        #expect(diffTab.noticeView?.notice == identical)
    }

    /// 衝突のバナーは改行コードの混在のバナーより上に積む
    @Test func diskBannersAreStackedAboveTheLineEndingBanner() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["mixed.txt": "a\nb\r\nc\n"])
        let document = await fixture.open("mixed.txt", .pinned)
        let controller = try fixture.controller(for: document)
        #expect(controller.banners.map(\.kind) == [.mixedLineEndings])
        try type("X", at: 0, in: controller)
        try write("a\nb\r\nc\nd\r\n", to: "mixed.txt", in: fixture)

        await deliver("mixed.txt", to: fixture)

        #expect(controller.banners.map(\.kind) == [.diskConflict, .mixedLineEndings])
    }

    // MARK: - ディスク上にない（ED-04）

    /// 開いているファイルを外で削除すると、タブは残って取り消し線とラベルで示され、バナーが出る
    @Test(arguments: [false, true])
    func deletedFileIsShownInTheTabAndABanner(edited: Bool) async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "one\n"])
        let document = await fixture.open("a.txt", .pinned)
        let controller = try fixture.controller(for: document)
        if edited {
            try type("X", at: 0, in: controller)
        }
        var closeRequests: [OpenDocument] = []
        var recreateRequests: [OpenDocument] = []
        fixture.tabs.onCloseRequest = { closeRequests.append($0) }
        fixture.tabs.onRecreateRequest = { recreateRequests.append($0) }
        try remove("a.txt", in: fixture)

        await deliver("a.txt", to: fixture)

        #expect(fixture.documents.documents.map(\.path) == [path("a.txt")])
        let tab = try #require(fixture.tabs.tabBar.tabViews.first)
        #expect(tab.item.isMissingOnDisk)
        let attributes = tab.titleField.attributedStringValue.attributes(at: 0, effectiveRange: nil)
        #expect(attributes[.strikethroughStyle] as? Int == NSUnderlineStyle.single.rawValue)
        let label = try #require(tab.accessibilityLabel())
        #expect(label.hasPrefix("a.txt"))
        #expect(label != "a.txt")
        #expect(tab.toolTip != "a.txt")

        let banner = try #require(controller.banners.first)
        #expect(controller.banners.map(\.kind) == [.missingOnDisk])
        #expect(banner.accessibilityIdentifier() == "missing-file-banner")
        #expect(!banner.isClosable)
        // 「保存して作り直す」「タブを閉じる」はウィンドウの流れ（確認、シート）に渡す
        banner.actionButtons[0].performClick(nil)
        banner.actionButtons[1].performClick(nil)
        #expect(recreateRequests.map(\.path) == [path("a.txt")])
        #expect(closeRequests.map(\.path) == [path("a.txt")])
        #expect(!document.isClosed)

        // 元のパスにファイルが戻れば、表示も戻る
        try write("one\n", to: "a.txt", in: fixture)
        await deliver("a.txt", to: fixture)
        #expect(fixture.tabs.tabBar.tabViews.first?.item.isMissingOnDisk == false)
        #expect(fixture.tabs.tabBar.tabViews.first?.accessibilityLabel()?.contains("a.txt") == true)
        #expect(controller.banners.isEmpty)
    }

    // MARK: - 自動保存の失敗（ED-08）

    /// 自動保存の失敗はタブのバナーで知らせる。閉じた失敗は出し直さず、新しい失敗は出す。「保存」はウィンドウの保存に渡す
    @Test func autosaveFailureIsShownInABanner() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["sjis.txt": Data([0x82, 0xA0, 0x0D, 0x0A])])
        let document = await fixture.open("sjis.txt", .pinned)
        let controller = try fixture.controller(for: document)
        try type("😀", at: 1, in: controller)
        var saveRequests: [OpenDocument] = []
        fixture.tabs.onSaveRequest = { saveRequests.append($0) }

        _ = await fixture.documents.autosave(on: .inactive, policy: .default)
        await settle(fixture)

        #expect(document.hasUnsavedChanges)
        let banner = try #require(controller.banners.first)
        #expect(controller.banners.map(\.kind) == [.autosaveFailed])
        #expect(banner.accessibilityIdentifier() == "autosave-failure-banner")
        #expect(banner.isClosable)
        #expect(banner.messageField.stringValue.contains("sjis.txt"))
        banner.actionButtons[0].performClick(nil)
        #expect(saveRequests.map(\.path) == [path("sjis.txt")])

        banner.closeButton.performClick(nil)
        #expect(controller.banners.isEmpty)
        controller.applyDiskState()
        #expect(controller.banners.isEmpty)

        _ = await fixture.documents.autosave(on: .inactive, policy: .default)
        await settle(fixture)
        #expect(controller.banners.map(\.kind) == [.autosaveFailed])
    }
}

/// 非アクティブ時の自動保存と、バナーの操作のウィンドウの流れ（T13。仕様 ED-08、ED-04。設計書 2.2）。
/// ウィンドウは作るが画面には出さず、確認は偽物が答える
@MainActor
final class AutosaveWindowTests {
    private let fixture: SaveAndCloseFixture
    private var prompter: FakeUnsavedChangesPrompter { fixture.prompter }

    init() throws {
        fixture = try SaveAndCloseFixture()
    }

    /// 監視の変化を渡して照合を待つ
    private func deliver(_ path: String, to controller: WorkspaceWindowController) async {
        controller.session.documents.workspaceDidChange(.workTree(WorkspaceChangeSet([FileSystemEvent(path: WorkspacePath(path)!, scope: .item)])))
        await controller.session.documents.waitForPendingDiskChecks()
    }

    /// ウィンドウがメインでなくなると、未保存の文書がすべて確かめずに保存される
    @Test func resigningMainSavesAllUnsavedDocuments() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("b.txt", in: controller)
        try fixture.edit(a)
        try fixture.edit(b)

        controller.windowDidResignMain(Notification(name: NSWindow.didResignMainNotification, object: controller.window))
        await controller.autosaveTask?.value

        #expect(try fixture.diskText(of: "a.txt", in: controller) == "xa\n")
        #expect(try fixture.diskText(of: "b.txt", in: controller) == "xb\n")
        #expect(!a.hasUnsavedChanges && !b.hasUnsavedChanges)
        #expect(prompter.events.isEmpty)
    }

    /// アプリが非アクティブになると、すべてのワークスペースのウィンドウで保存される
    @Test func resigningActiveSavesEveryWindow() async throws {
        defer { await fixture.tearDown() }
        let first = try await fixture.openWorkspace("First", texts: ["a.txt": "a\n"])
        let second = try await fixture.openWorkspace("Second", texts: ["b.txt": "b\n"])
        try fixture.edit(await fixture.open("a.txt", in: first))
        try fixture.edit(await fixture.open("b.txt", in: second))

        fixture.manager.autosaveAllWindows()
        await first.autosaveTask?.value
        await second.autosaveTask?.value

        #expect(try fixture.diskText(of: "a.txt", in: first) == "xa\n")
        #expect(try fixture.diskText(of: "b.txt", in: second) == "xb\n")
    }

    /// 設定で切ると自動保存しない（既定はオン。仕様 7.11）
    @Test func autosaveCanBeTurnedOff() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let a = await fixture.open("a.txt", in: controller)
        try fixture.edit(a)
        fixture.manager.settings.autosavesWhenInactive = false

        controller.requestAutosave()

        #expect(controller.autosaveTask == nil)
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
        #expect(a.hasUnsavedChanges)
    }

    /// タブを閉じる確認の最中は自動保存しない。「保存しない」を選ぶ前に書かない（T12 の流れとの兼ね合い）
    @Test func noAutosaveWhileAskingToSaveBeforeClosingATab() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let a = await fixture.open("a.txt", in: controller)
        try fixture.edit(a)
        var autosaveStarted: Bool?
        prompter.onAskToSaveChanges = { _ in
            // 確認のシートを出している間に、別のアプリへ切り替えた
            controller.requestAutosave()
            autosaveStarted = controller.autosaveTask != nil
        }
        prompter.saveChangesAnswers = [.dontSave]

        controller.closeEditorTab(a)
        await controller.closeFlowTask?.value

        #expect(autosaveStarted == false)
        #expect(a.isClosed)
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
    }

    /// ウィンドウを閉じる確認で「保存しない」を選んで閉じた後、メインでなくなっても書かない
    @Test func noAutosaveAfterTheWindowClosed() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let a = await fixture.open("a.txt", in: controller)
        try fixture.edit(a)
        prompter.saveChangesAnswers = [.dontSave]
        let window = try #require(controller.window)

        #expect(!controller.windowShouldClose(window))
        await controller.closeFlowTask?.value
        controller.windowDidResignMain(Notification(name: NSWindow.didResignMainNotification, object: window))

        #expect(controller.autosaveTask == nil)
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
    }

    /// 終了の流れの最中は自動保存しない。終了しなかったら戻す
    @Test func noAutosaveWhileTerminating() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let a = await fixture.open("a.txt", in: controller)
        try fixture.edit(a)

        fixture.manager.beginTerminationReview()
        controller.requestAutosave()
        #expect(controller.autosaveTask == nil)

        fixture.manager.endTerminationReview()
        controller.requestAutosave()
        await controller.autosaveTask?.value
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "xa\n")
    }

    /// 衝突の文書とディスク上にない文書は自動保存しない（外部の変更を上書きしない、削除したファイルを作り直さない）
    @Test func autosaveSkipsConflictedAndMissingDocuments() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "b.txt": "b\n", "c.txt": "c\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("b.txt", in: controller)
        let c = await fixture.open("c.txt", in: controller)
        try fixture.edit(a)
        try fixture.edit(b)
        try fixture.edit(c)
        try Data("agent\n".utf8).write(to: fixture.url(of: "a.txt", in: controller))
        try FileManager.default.removeItem(at: fixture.url(of: "b.txt", in: controller))
        await deliver("a.txt", to: controller)
        await deliver("b.txt", to: controller)

        controller.requestAutosave()
        await controller.autosaveTask?.value

        #expect(a.diskStatus == .conflict && b.diskStatus == .missing)
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "agent\n")
        #expect(!FileManager.default.fileExists(atPath: fixture.url(of: "b.txt", in: controller).path(percentEncoded: false)))
        #expect(try fixture.diskText(of: "c.txt", in: controller) == "xc\n")
        #expect(a.hasUnsavedChanges && b.hasUnsavedChanges && !c.hasUnsavedChanges)
        #expect(prompter.events.isEmpty)
    }

    /// 「保存して作り直す」で元のパスに書かれる。元のフォルダがなければシートで知らせる
    @Test func recreateWritesTheMissingFile() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n", "dir/b.txt": "b\n"])
        let a = await fixture.open("a.txt", in: controller)
        let b = await fixture.open("dir/b.txt", in: controller)
        try FileManager.default.removeItem(at: fixture.url(of: "a.txt", in: controller))
        try FileManager.default.removeItem(at: fixture.url(of: "dir", in: controller))
        await deliver("a.txt", to: controller)
        await deliver("dir/b.txt", to: controller)
        #expect(a.diskStatus == .missing && b.diskStatus == .missing)

        controller.editorTabs.onRecreateRequest?(a)
        await controller.bannerSaveTask?.value
        #expect(try fixture.diskText(of: "a.txt", in: controller) == "a\n")
        #expect(a.diskStatus == .present)

        controller.editorTabs.onRecreateRequest?(b)
        await controller.bannerSaveTask?.value
        #expect(b.diskStatus == .missing)
        #expect(prompter.failures == [
            ErrorPresenter.content(forSaving: "b.txt", result: .failed(.itemNotFound(WorkspacePath("dir/b.txt")!))),
        ])
    }

    /// ディスク上にない文書のバナーの「タブを閉じる」は、未保存なら確認を通す（直接閉じない）
    @Test func closeTabFromTheMissingBannerAsksFirst() async throws {
        defer { await fixture.tearDown() }
        let controller = try await fixture.openWorkspace("Project", texts: ["a.txt": "a\n"])
        let a = await fixture.open("a.txt", in: controller)
        try fixture.edit(a)
        try FileManager.default.removeItem(at: fixture.url(of: "a.txt", in: controller))
        await deliver("a.txt", to: controller)
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: a))
        _ = documentController.view
        documentController.applyModelChanges()
        let banner = try #require(documentController.banners.first { $0.kind == .missingOnDisk })
        prompter.saveChangesAnswers = [.cancel]

        banner.actionButtons[1].performClick(nil)
        await controller.closeFlowTask?.value

        #expect(prompter.events == [.saveChanges("a.txt")])
        #expect(!a.isClosed)
    }
}
