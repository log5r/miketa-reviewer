import AppKit
import DiffCore
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 中央のタブ（設計書 2.3）とエディタの画面（設計書 8.1）。仕様 ED-01、ED-05、ED-06、ED-10。画面には出さない。
@MainActor
final class EditorTabsTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "EditorTabsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private func makeFixture(_ files: [String: String]) throws -> EditorTabsFixture {
        try makeFixture(data: files.mapValues { Data($0.utf8) })
    }

    private func makeFixture(data files: [String: Data]) throws -> EditorTabsFixture {
        let fixture = try EditorTabsFixture(files: files, in: temporaryDirectory)
        fixtures.append(fixture)
        return fixture
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    // MARK: - タブの並びと選択

    @Test func tabBarAndTabViewFollowTheModel() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a", "b.txt": "b", "c.txt": "c"])
        let a = await fixture.open("a.txt", .pinned)
        await fixture.open("b.txt", .pinned)
        // 新しいタブは選択中のタブの右に入る
        fixture.documents.select(a)
        let c = await fixture.open("c.txt", .preview)

        #expect(fixture.tabNames == ["a.txt", "c.txt", "b.txt"])
        #expect(fixture.tabs.tabViewController.tabViewItems.map { ($0.viewController as? DocumentViewController)?.document.name }
            == ["a.txt", "c.txt", "b.txt"])
        #expect(fixture.tabs.tabViewController.selectedTabViewItemIndex == 1)
        #expect(fixture.tabs.tabBar.selectedID == ObjectIdentifier(c))
        #expect(fixture.tabs.selectedDocumentViewController?.document === c)
    }

    @Test func previewIsReplacedInPlaceAndItsViewControllerIsRemoved() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a", "b.txt": "b", "c.txt": "c"])
        await fixture.open("a.txt", .pinned)
        let b = await fixture.open("b.txt", .preview)
        let bController = try #require(fixture.tabs.documentViewController(for: b))
        await fixture.open("c.txt", .preview)

        #expect(fixture.tabNames == ["a.txt", "c.txt"])
        #expect(fixture.tabs.tabViewController.tabViewItems.count == 2)
        #expect(!fixture.tabs.documentViewControllers.contains { $0 === bController })
        #expect(fixture.tabs.tabBar.tabViews.map(\.item.isPreview) == [false, true])
    }

    @Test func switchingTabsKeepsEachEditorAndItsState() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "first\nsecond\n", "b.txt": "other"])
        let a = await fixture.open("a.txt", .pinned)
        let aController = try fixture.controller(for: a)
        let aEditor = try #require(aController.editor)
        aEditor.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        aEditor.textView.setSelectedRange(NSRange(location: 3, length: 2))

        let b = await fixture.open("b.txt", .pinned)
        #expect(fixture.tabs.selectedDocumentViewController?.document === b)
        fixture.documents.select(a)
        await fixture.settle()

        // 同じエディタ（タブごとに持つ）で、編集と選択が残っている
        #expect(try fixture.controller(for: a).editor === aEditor)
        #expect(aEditor.textView.string == "Xfirst\nsecond\n")
        #expect(aEditor.textView.selectedRange() == NSRange(location: 3, length: 2))
    }

    @Test func clickingATabSelectsItAndDoubleClickPinsIt() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a", "b.txt": "b"])
        let a = await fixture.open("a.txt", .pinned)
        let b = await fixture.open("b.txt", .preview)

        let aTab = try #require(fixture.tabs.tabBar.tabView(for: ObjectIdentifier(a)))
        aTab.mouseDown(with: MouseEvents.down(clickCount: 1, in: fixture.window))
        #expect(fixture.documents.selected === a)

        let bTab = try #require(fixture.tabs.tabBar.tabView(for: ObjectIdentifier(b)))
        bTab.mouseDown(with: MouseEvents.down(clickCount: 1, in: fixture.window))
        bTab.mouseDown(with: MouseEvents.down(clickCount: 2, in: fixture.window))
        #expect(fixture.documents.selected === b)
        #expect(!b.isPreview)
        await fixture.settle()
        #expect(fixture.tabs.tabBar.tabViews.map(\.item.isPreview) == [false, false])
    }

    // MARK: - プレビューと編集（ED-10）

    @Test func editingInThePreviewPinsIt() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a", "b.txt": "b"])
        let a = await fixture.open("a.txt", .preview)
        let editor = try #require(try fixture.controller(for: a).editor)

        editor.textView.insertText("edit", replacementRange: NSRange(location: 0, length: 0))
        #expect(!a.isPreview)

        // 次のプレビューは別のタブになり、編集した文書は残る
        await fixture.open("b.txt", .preview)
        #expect(fixture.tabNames == ["a.txt", "b.txt"])
        #expect(editor.textView.string.hasPrefix("edit"))
        #expect(fixture.documents.document(at: path("a.txt")) === a)
    }

    @Test func previewTabIsItalicAndDescribedAsPreview() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a", "b.txt": "b"])
        let a = await fixture.open("a.txt", .pinned)
        let b = await fixture.open("b.txt", .preview)
        let aTab = try #require(fixture.tabs.tabBar.tabView(for: ObjectIdentifier(a)))
        let bTab = try #require(fixture.tabs.tabBar.tabView(for: ObjectIdentifier(b)))

        #expect(NSFontManager.shared.traits(of: try #require(bTab.titleField.font)).contains(.italicFontMask))
        #expect(!NSFontManager.shared.traits(of: try #require(aTab.titleField.font)).contains(.italicFontMask))
        #expect(bTab.accessibilityRoleDescription() == String(localized: "Preview Tab"))
        #expect(aTab.accessibilityRoleDescription() == String(localized: "Tab"))
    }

    // MARK: - アクセシビリティ（設計書 2.3）

    @Test func tabsAndDraftRowsDisambiguateMatchingFileNames() async throws {
        defer { tearDown() }
        let paths = ["README.md", "Notes/README.md", "Other/Notes/README.md"]
        let fixture = try makeFixture(Dictionary(uniqueKeysWithValues: paths.map { ($0, "heading") }))
        let comments = fixture.session.reviewComments
        for path in paths {
            _ = await fixture.open(path, .pinned)
            comments.add(source: .editor(try #require(WorkspacePath(path))), side: .new, lines: 0...0, excerpt: ["heading"], body: "Review")
        }
        let list = ReviewDraftsViewController(reviewComments: comments)
        _ = list.view
        for (index, path) in paths.enumerated() {
            let tab = fixture.tabs.tabBar.tabViews[index]
            #expect(tab.titleField.stringValue == path)
            #expect(tab.accessibilityLabel() == path)
            let cell = try #require(list.tableView(list.tableView, viewFor: list.tableView.tableColumns.first, row: index) as? ReviewDraftCellView)
            #expect(cell.placeLabel.stringValue.contains(path))
            #expect(cell.accessibilityLabel()?.contains(path) == true)
        }
    }

    @Test func tabsHaveRolesLabelsValuesAndIdentifiers() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["Sources/a.swift": "a", "b.txt": "b"])
        let a = await fixture.open("Sources/a.swift", .pinned)
        let b = await fixture.open("b.txt", .pinned)
        let bar = fixture.tabs.tabBar

        #expect(bar.accessibilityRole() == .tabGroup)
        #expect(bar.accessibilityLabel() == String(localized: "Open Files"))
        #expect(bar.accessibilityIdentifier() == EditorTabBarView.accessibilityIdentifierValue)
        #expect((bar.accessibilityChildren() as? [EditorTabItemView])?.count == 2)

        let aTab = try #require(bar.tabView(for: ObjectIdentifier(a)))
        #expect(aTab.accessibilityRole() == .radioButton)
        #expect(aTab.accessibilityLabel() == "a.swift")
        #expect(aTab.accessibilityIdentifier() == "editor-tab:Sources/a.swift")
        #expect(aTab.toolTip == "Sources/a.swift")
        #expect((aTab.accessibilityValue() as? NSNumber)?.intValue == 0)
        #expect((bar.tabView(for: ObjectIdentifier(b))?.accessibilityValue() as? NSNumber)?.intValue == 1)

        // 押す操作で選ぶ
        #expect(aTab.accessibilityPerformPress())
        #expect(fixture.documents.selected === a)
    }

    @Test func textViewIsLabeledWithTheFileName() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["Sources/a.swift": "a"])
        let a = await fixture.open("Sources/a.swift", .pinned)
        let editor = try #require(try fixture.controller(for: a).editor)
        #expect(editor.textView.accessibilityLabel() == "a.swift")
    }

    // MARK: - タブの幅（あふれ方）

    /// 作った時点で中の制約が満たせる大きさを持つ（幅 0 では制約がぶつかり、AppKit が制約を外す）
    @Test func newTabFitsItsConstraintsBeforeLayout() {
        let item = EditorTabBarItem(id: ObjectIdentifier(NSObject.self), name: "a.txt", relativePath: "a.txt", isPreview: true)
        let view = EditorTabItemView(item: item, icon: NSImage())
        #expect(view.frame.width == EditorTabBarView.minimumTabWidth)
        #expect(view.frame.height == EditorTabBarView.height)
        view.layoutSubtreeIfNeeded()
        #expect(!view.hasAmbiguousLayout)
        #expect(view.iconView.frame.width == 16)
        #expect(view.titleField.frame.minX >= view.iconView.frame.maxX)
    }

    @Test func tabsShareTheWidthAndScrollWhenNarrow() async throws {
        #expect(EditorTabBarView.tabWidth(barWidth: 600, count: 3) == 200)
        #expect(EditorTabBarView.tabWidth(barWidth: 600, count: 10) == EditorTabBarView.minimumTabWidth)
        #expect(EditorTabBarView.tabWidth(barWidth: 600, count: 0) == 0)

        defer { tearDown() }
        let files = Dictionary(uniqueKeysWithValues: (0..<12).map { ("file\($0).txt", "\($0)") })
        let fixture = try makeFixture(files)
        for index in 0..<12 {
            await fixture.open("file\(index).txt", .pinned)
        }
        let bar = fixture.tabs.tabBar
        bar.layoutSubtreeIfNeeded()
        let widths = bar.tabViews.map(\.frame.width)
        #expect(widths.allSatisfy { $0 >= EditorTabBarView.minimumTabWidth })
        // 選択中（最後に開いた）タブが見えている
        let selected = try #require(bar.tabViews.last)
        let visible = bar.scrollView.contentView.bounds
        #expect(visible.contains(NSPoint(x: selected.frame.midX, y: selected.frame.midY)))
    }

    // MARK: - 案内（ED-06、G1）と開けなかったとき

    @Test func binaryFileShowsANoticeWithFileActions() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(data: ["image.png": Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0x0D])])
        let document = await fixture.open("image.png", .preview)
        let controller = try fixture.controller(for: document)

        let notice = try #require(controller.noticeView)
        #expect(controller.editor == nil)
        #expect(notice.notice.kind == .binary)
        #expect(notice.accessibilityIdentifier() == "binary-file-notice")
        #expect(notice.titleField.stringValue == "image.png")
        #expect(notice.quickLookButton != nil)

        try #require(notice.openWithDefaultAppButton).performClick(nil)
        #expect(fixture.openedWithDefaultApp.map(\.lastPathComponent) == ["image.png"])
    }

    @Test func undecodableFileShowsItsOwnNoticeWithoutEditing() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(data: ["latin1.txt": Data([0x63, 0x61, 0x66, 0xE9, 0x0A, 0xFF, 0xFE, 0xFD])])
        let document = await fixture.open("latin1.txt", .preview)
        let controller = try fixture.controller(for: document)

        let notice = try #require(controller.noticeView)
        #expect(controller.editor == nil)
        #expect(notice.notice.kind == .undecodable)
        #expect(notice.accessibilityIdentifier() == "undecodable-file-notice")
        #expect(notice.messageField.stringValue != DocumentPresentation(content: .binary, name: "x").notice?.message)
        #expect(notice.openWithDefaultAppButton != nil)
    }

    @Test func missingFileShowsTheReasonInTheTab() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a"])
        let document = await fixture.open("gone.txt", .pinned)
        let controller = try fixture.controller(for: document)

        let notice = try #require(controller.noticeView)
        #expect(notice.notice.kind == .failed)
        #expect(notice.accessibilityIdentifier() == "open-failure-notice")
        #expect(notice.titleField.stringValue.contains("gone.txt"))
        #expect(notice.messageField.stringValue == String(localized: "The file doesn’t exist."))
        #expect(notice.quickLookButton == nil)

        // ファイルができてからもう一度開くと、読み直してエディタを出す
        try EditorTabsFixture.write(Data("now".utf8), to: "gone.txt", in: fixture.folder)
        await fixture.open("gone.txt", .pinned)
        #expect(controller.editor?.textView.string == "now")
        #expect(controller.noticeView == nil)
    }

    // MARK: - 読み込み中の表示（手で進める待ちで、実時間に依存しない）

    @Test func loadingIndicatorAppearsOnlyAfterTheDelay() async throws {
        let sleeper = ManualSleeper()
        let view = DocumentLoadingView(sleep: sleeper.sleep)
        #expect(view.accessibilityIdentifier() == DocumentLoadingView.accessibilityIdentifierValue)

        // 遅れの前は出ない
        await sleeper.waitUntilSleeping()
        #expect(sleeper.requested == [.milliseconds(300)])
        #expect(!view.isShowingIndicator)

        // 遅れの後に出る
        sleeper.fire()
        await view.waitForReveal()
        #expect(view.isShowingIndicator)
    }

    /// 読み込み中のタブの画面。読み込みは `gate` を開くまで終わらない（実時間に依存しない）
    private func makeLoadingController(
        _ fixture: EditorTabsFixture, path relative: String, sleeper: ManualSleeper, gate: ReadGate
    ) throws -> (DocumentViewController, OpenDocuments, DocumentLoadingView) {
        let documents = OpenDocuments(
            content: HeldFileContents(base: fixture.session.host, gate: gate),
            makeTextDocument: TextStorageBuffer.makeDocument(decoded:diskFingerprint:)
        )
        let document = documents.open(path(relative), presentation: .pinned)
        let controller = DocumentViewController(
            document: document,
            documents: documents,
            settings: fixture.settings,
            locator: WorkspaceFileLocator(session: fixture.session),
            commands: FileCommandEnvironment(pasteboard: fixture.pasteboard) { _ in },
            iconProvider: FileTreeIconProvider()
        )
        controller.loadingIndicatorSleep = sleeper.sleep
        _ = controller.view
        return (controller, documents, try #require(controller.loadingView))
    }

    @Test func loadingIndicatorAppearsWhenReadingTakesLongerThanTheDelay() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a"])
        let sleeper = ManualSleeper()
        let gate = ReadGate()
        let (controller, documents, loading) = try makeLoadingController(fixture, path: "a.txt", sleeper: sleeper, gate: gate)

        // 遅れの前は出ない
        await sleeper.waitUntilSleeping()
        #expect(sleeper.requested == [DocumentLoadingView.defaultDelay])
        #expect(!loading.isShowingIndicator)

        // 読み終える前に遅れが過ぎたら出る
        sleeper.fire()
        await loading.waitForReveal()
        #expect(loading.isShowingIndicator)

        // 読み終えたらエディタに替わる
        await gate.open()
        await documents.waitForPendingLoads()
        controller.applyModelChanges()
        #expect(controller.loadingView == nil)
        #expect(controller.editor?.textView.string == "a")
    }

    @Test func loadingIndicatorDoesNotAppearWhenReadingFinishesFirst() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a"])
        let sleeper = ManualSleeper()
        let gate = ReadGate()
        let (controller, documents, loading) = try makeLoadingController(fixture, path: "a.txt", sleeper: sleeper, gate: gate)
        await sleeper.waitUntilSleeping()

        // 遅れの前に読み終える
        await gate.open()
        await documents.waitForPendingLoads()
        controller.applyModelChanges()
        #expect(controller.loadingView == nil)
        #expect(loading.superview == nil)

        // 後から時間が来ても出さない
        sleeper.fire()
        await loading.waitForReveal()
        #expect(!loading.isShowingIndicator)
    }

    // MARK: - 改行コードの混在（ED-05）

    @Test func mixedLineEndingsShowABannerThatStaysClosed() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["mixed.txt": "a\nb\nc\r\nd", "plain.txt": "a\nb\n"])
        let mixed = await fixture.open("mixed.txt", .pinned)
        let controller = try fixture.controller(for: mixed)

        let banner = try #require(controller.banners.first)
        #expect(controller.banners.count == 1)
        #expect(banner.kind == .mixedLineEndings)
        #expect(banner.accessibilityIdentifier() == "line-ending-banner")
        #expect(banner.messageField.stringValue.contains("LF 2"))
        #expect(banner.messageField.stringValue.contains("CRLF 1"))
        #expect(banner.actionButtons.isEmpty)

        banner.closeButton.performClick(nil)
        #expect(controller.banners.isEmpty)
        controller.applyModelChanges()
        #expect(controller.banners.isEmpty)

        let plain = await fixture.open("plain.txt", .pinned)
        #expect(try fixture.controller(for: plain).banners.isEmpty)
    }

    // MARK: - カーソルとスクロールの位置（WS-05）

    @Test func viewStateIsRestoredWhenTheTabIsShownAndRecordedAfterwards() async throws {
        defer { tearDown() }
        let text = (0..<400).map { "line \($0)" }.joined(separator: "\n")
        let fixture = try makeFixture(["long.txt": text, "other.txt": "x"])
        let saved = TextViewState(selection: 1000..<1004, firstVisibleLine: 150)
        await fixture.documents.restore(OpenDocumentsState(
            tabs: [
                OpenDocumentTabState(path: path("other.txt")),
                OpenDocumentTabState(path: path("long.txt"), viewState: saved),
            ],
            selectedPath: path("long.txt")
        ))
        await fixture.settle()
        let document = try #require(fixture.documents.document(at: path("long.txt")))
        let controller = try fixture.controller(for: document)
        controller.view.layoutSubtreeIfNeeded()
        let editor = try #require(controller.editor)
        let lineIndex = try #require(document.textDocument?.lineIndex)

        #expect(!controller.needsViewStateRestore)
        #expect(editor.textView.selectedRange() == NSRange(location: 1000, length: 4))
        let visible = editor.textView.engine.visibleCharacterRange()
        #expect(lineIndex.line(containing: visible.location) == 150)
        // 当てただけでは記録した値は変わらない
        #expect(document.viewState == saved)

        // 選択とスクロールの変化を記録する
        editor.textView.setSelectedRange(NSRange(location: 7, length: 0))
        #expect(document.viewState?.selection == 7..<7)
        editor.contentView.scroll(to: .zero)
        editor.reflectScrolledClipView(editor.contentView)
        #expect(document.viewState?.firstVisibleLine == 0)
        #expect(fixture.documents.state.tabs.last?.viewState == document.viewState)
    }

    @Test func viewStateOutsideTheTextIsClamped() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["short.txt": "one\ntwo"])
        await fixture.documents.restore(OpenDocumentsState(
            tabs: [OpenDocumentTabState(path: path("short.txt"), viewState: TextViewState(selection: 50..<80, firstVisibleLine: 90))],
            selectedPath: path("short.txt")
        ))
        await fixture.settle()
        let document = try #require(fixture.documents.selected)
        let controller = try fixture.controller(for: document)
        controller.view.layoutSubtreeIfNeeded()

        #expect(controller.editor?.textView.selectedRange() == NSRange(location: 7, length: 0))
    }

    // MARK: - メニュー

    @Test func quickLookIsEnabledOnlyForNotices() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(data: ["a.txt": Data("a".utf8), "image.png": Data([0x89, 0x50, 0x00, 0x00])])
        let textDocument = await fixture.open("a.txt", .pinned)
        let binaryDocument = await fixture.open("image.png", .pinned)
        let text = try fixture.controller(for: textDocument)
        let binary = try fixture.controller(for: binaryDocument)
        let item = NSMenuItem(title: "", action: #selector(DocumentViewController.toggleQuickLook(_:)), keyEquivalent: "")

        #expect(!text.validateMenuItem(item))
        #expect(binary.validateMenuItem(item))
    }
}

/// 中身から見せ方を決める（設計書 8.1）。G1 の分岐はここの 1 か所
@MainActor
struct DocumentPresentationTests {
    @Test func contentDecidesThePresentation() {
        #expect(DocumentPresentation(content: .notLoaded, name: "a") == .loading)
        #expect(DocumentPresentation(content: .loading, name: "a") == .loading)
        #expect(DocumentPresentation(content: .binary, name: "a.png").notice?.kind == .binary)
        #expect(DocumentPresentation(content: .binary, name: "a.png").notice?.offersFileActions == true)
        #expect(DocumentPresentation(content: .undecodable, name: "a.txt").notice?.kind == .undecodable)
        #expect(DocumentPresentation(content: .undecodable, name: "a.txt").notice?.offersFileActions == true)
        let failed = DocumentPresentation(content: .failed(.permissionDenied(WorkspacePath("a.txt")!)), name: "a.txt")
        #expect(failed.notice?.kind == .failed)
        #expect(failed.notice?.offersFileActions == false)
        #expect(failed.notice?.message == String(localized: "You don’t have permission to read the file."))
    }

    @Test(arguments: [
        WorkspaceError.itemNotFound(WorkspacePath("a.txt")!),
        .permissionDenied(WorkspacePath("a.txt")!),
        .fileTooLarge(WorkspacePath("a.txt")!, size: 300_000_000),
        .notARegularFile(WorkspacePath("a.txt")!),
        .modifiedOnDisk(WorkspacePath("a.txt")!),
        .fileSystemFailed(WorkspacePath("a.txt")!, errno: EIO),
    ])
    func openingErrorsNameTheFileAndExplainTheReason(error: WorkspaceError) {
        let content = ErrorPresenter.content(forOpening: "a.txt", error: error)
        #expect(content.message.contains("a.txt"))
        #expect(!content.informativeText.isEmpty)
    }

    @Test func lineEndingBannerListsTheCounts() {
        let message = LineEndingBannerText.message(for: LineEndingStatistics(lf: 120, crlf: 3), newLineEnding: .lf)
        #expect(message.contains("LF 120"))
        #expect(message.contains("CRLF 3"))
        #expect(!message.contains("CR 0"))
    }
}

private extension DocumentPresentation {
    var notice: FileNotice? {
        if case .notice(let notice) = self { notice } else { nil }
    }
}
