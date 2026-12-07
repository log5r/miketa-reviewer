import AppKit
import DiffCore
import Foundation
import GitKit
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// 差分の計算の代わり。比較対象ごとに決めた結果をその場で写す
@MainActor
final class FakeDiffLoader: DiffLoading {
    struct Load: Equatable {
        var path: WorkspacePath
        var comparison: DiffComparison
        var allowsLargeFile: Bool
    }

    /// 比較対象ごとの結果。なければ計算中のまま
    var results: [DiffComparison: DiffDocumentContent] = [:]
    private(set) var loads: [Load] = []
    private(set) var cancelCount = 0

    func loadDiff(of document: OpenDocument) {
        guard let diff = document.diff, let comparison = diff.comparison else { return }
        loads.append(Load(path: document.path, comparison: comparison, allowsLargeFile: diff.allowsLargeFile))
        let generation = diff.beginLoading()
        if let result = results[comparison] {
            diff.deliver(result, generation: generation)
        }
    }

    func cancelDiff(of document: OpenDocument) {
        cancelCount += 1
        document.diff?.cancelLoading()
    }
}

/// 差分のタブ（T43。設計書 2.5 の「差分のタブ」。仕様 DF-13、DF-17、WS-05）
@MainActor
final class DiffTabTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []
    private let loader = FakeDiffLoader()

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "DiffTabTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private func makeFixture(_ files: [String: String] = ["a.txt": "one\ntwo\n"]) throws -> EditorTabsFixture {
        let fixture = try EditorTabsFixture(files: files.mapValues { Data($0.utf8) }, in: temporaryDirectory)
        fixture.documents.diffLoader = loader
        fixtures.append(fixture)
        return fixture
    }

    private static func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    private static func textContent(old: String = "one\ntwo\n", new: String = "one\nTWO\n", notes: [DiffNote] = []) async throws -> DiffDocumentContent {
        let content = try await DiffViewContent.make(title: "a.txt", old: old, new: new)
        return .loaded(DiffTabContent(
            body: .text(TextDiff(diff: content.diff, oldLines: content.oldLines, newLines: content.newLines)),
            notes: notes
        ))
    }

    private static func isLoading(_ content: DiffDocumentContent) -> Bool {
        if case .loading = DiffTabPresentation.display(of: content, title: "a.txt") { true } else { false }
    }

    private static func notice(of content: DiffDocumentContent) -> DiffTabPresentation.Notice? {
        if case .notice(let notice) = DiffTabPresentation.display(of: content, title: "a.txt") { notice } else { nil }
    }

    /// 差分のタブを開き、画面に写す
    private func openDiff(
        _ fixture: EditorTabsFixture, _ path: String = "a.txt", comparison: DiffComparison = .workingTreeToIndex,
        _ presentation: FileOpenRequest.Presentation = .pinned
    ) throws -> (OpenDocument, DiffTabViewController) {
        let document = fixture.documents.openDiff(Self.path(path), comparison: comparison, presentation: presentation)
        fixture.tabs.applyModelChanges()
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        return (document, controller)
    }

    // MARK: - 見せ方（DF-17）

    @Test func displayForEachBody() async throws {
        #expect(Self.isLoading(.notLoaded))
        #expect(Self.isLoading(.loading))

        guard case .diff(let diff) = DiffTabPresentation.display(of: try await Self.textContent(), title: "a.txt") else {
            Issue.record("テキストの差分を出していない")
            return
        }
        #expect(diff.title == "a.txt")
        #expect(diff.newLines == ["one", "TWO"])

        let identical = try #require(Self.notice(of: .loaded(DiffTabContent(body: .identical))))
        #expect(identical.actionTitle == nil)

        // 片側がないときの大きさは「なし」
        let binary = try #require(Self.notice(of: .loaded(DiffTabContent(body: .binary(oldSize: nil, newSize: 2048)))))
        #expect(binary.actionTitle == nil)
        #expect(binary.message.contains(DiffTabPresentation.noneText))

        // 巨大ファイルだけ「差分を表示」がある（計画 2 の K10）
        let large = try #require(Self.notice(of: .loaded(DiffTabContent(body: .tooLarge(oldSize: 5_000_000, newSize: 6_000_000)))))
        #expect(large.actionTitle == DiffTabPresentation.showDiffTitle)
        #expect(large.title != binary.title)

        let old = ObjectID(hex: String(repeating: "a", count: 40))!
        let new = ObjectID(hex: String(repeating: "b", count: 40))!
        let submodule = try #require(Self.notice(of: .loaded(DiffTabContent(body: .submodule(old: old, new: new, workingTreeChanged: false)))))
        #expect(submodule.message.contains("aaaaaaa"))
        #expect(submodule.message.contains("bbbbbbb"))
        let moved = try #require(Self.notice(of: .loaded(DiffTabContent(body: .submodule(old: old, new: old, workingTreeChanged: true)))))
        #expect(moved.message != submodule.message)
    }

    /// リポジトリがないときと、読めなかったときで案内を分ける
    @Test func failureNoticeExplainsTheReason() throws {
        struct Failure: Error {}
        let notAvailable = try #require(Self.notice(of: .failed(RepositoryError.notAvailable)))
        let failed = try #require(Self.notice(of: .failed(Failure())))
        #expect(notAvailable.title == DiffTabPresentation.cannotShowTitle)
        #expect(notAvailable.message != failed.message)
        #expect(failed.actionTitle == nil)
    }

    /// 注記はどれも別の文で、元のパス、類似度、モード、エンコーディング、改行コードの名前を含む
    @Test func notesNameWhatChanged() {
        let notes: [DiffNote] = [
            .renamed(from: RepoPath("old/name.txt"), similarity: 87),
            .renamed(from: RepoPath("old/name.txt"), similarity: nil),
            .modeChanged(old: .regular, new: .executable),
            .encodingDiffers(old: TextFormat(encoding: .shiftJIS), new: TextFormat(encoding: .utf8, hasByteOrderMark: true)),
            .lineEndingDiffers(old: .crlf, new: .lf),
            .lfsPointer,
            .approximate,
        ]
        let texts = notes.map(DiffTabPresentation.text(of:))
        #expect(Set(texts).count == notes.count)
        #expect(texts[0].contains("old/name.txt"))
        #expect(texts[0].contains("87"))
        #expect(texts[2].contains("100644"))
        #expect(texts[2].contains("100755"))
        #expect(texts[3].contains(UnsavedChangesAlert.displayName(of: .shiftJIS)))
        #expect(texts[3].contains(DiffTabPresentation.name(of: TextFormat(encoding: .utf8, hasByteOrderMark: true))))
        #expect(texts[4].contains(LineEndingBannerText.name(of: .crlf)))
    }

    /// 未保存の変更のバナー（K8）は、作業ツリーを含む比較で、エディタのタブに未保存の変更があるときだけ
    @Test func unsavedBannerOnlyForWorkingTreeComparisons() {
        #expect(DiffTabPresentation.showsUnsavedBanner(comparison: .workingTreeToIndex, editorHasUnsavedChanges: true))
        #expect(DiffTabPresentation.showsUnsavedBanner(comparison: .workingTreeToHead, editorHasUnsavedChanges: true))
        #expect(!DiffTabPresentation.showsUnsavedBanner(comparison: .indexToHead, editorHasUnsavedChanges: true))
        #expect(!DiffTabPresentation.showsUnsavedBanner(comparison: .workingTreeToIndex, editorHasUnsavedChanges: false))
    }

    @Test func comparisonTitlesAreDistinct() {
        let titles = DiffComparison.allCases.map(DiffTabPresentation.title(of:))
        #expect(Set(titles).count == DiffComparison.allCases.count)
        #expect(DiffTabPresentation.tabAccessibilityLabel(name: "a.txt").contains("a.txt"))
    }

    // MARK: - タブの画面（DF-13）

    /// 開くと計算を求め、届いたら差分ビューと注記を出す
    @Test func diffTabShowsLoadedDiffAndNotes() async throws {
        defer { tearDown() }
        let fixture = try makeFixture()
        let (document, controller) = try openDiff(fixture)
        #expect(loader.loads == [FakeDiffLoader.Load(path: Self.path("a.txt"), comparison: .workingTreeToIndex, allowsLargeFile: false)])
        // まだ届いていない
        #expect(controller.loadingView != nil)
        #expect(controller.diffViewController == nil)

        let generation = try #require(document.diff).beginLoading()
        let delivered = try await Self.textContent(notes: [.lineEndingDiffers(old: .crlf, new: .lf)])
        #expect(try #require(document.diff).deliver(delivered, generation: generation))
        controller.applyModelChanges()

        let diffView = try #require(controller.diffViewController)
        #expect(diffView.content.newLines == ["one", "TWO"])
        #expect(controller.loadingView == nil)
        #expect(controller.noteTexts == [DiffTabPresentation.text(of: .lineEndingDiffers(old: .crlf, new: .lf))])
        #expect(controller.comparisonPopUp.indexOfSelectedItem == DiffComparison.allCases.firstIndex(of: .workingTreeToIndex))
    }

    /// 名前を変えて拡張子が変わったら、ハイライトの言語を決め直す
    @Test func renameUpdatesTheHighlightingLanguage() async throws {
        defer { tearDown() }
        let fixture = try makeFixture()
        let (document, controller) = try openDiff(fixture)
        let generation = try #require(document.diff).beginLoading()
        #expect(try #require(document.diff).deliver(try await Self.textContent(), generation: generation))
        controller.applyModelChanges()
        let diffView = try #require(controller.diffViewController)
        #expect(diffView.language == nil)

        // 名前を変えると読み直しになり、届いた中身を写すときに言語を決め直す
        _ = fixture.documents.relocate(for: PathMove(source: Self.path("a.txt"), destination: Self.path("a.swift")))
        let reloaded = try #require(document.diff).beginLoading()
        #expect(try #require(document.diff).deliver(try await Self.textContent(), generation: reloaded))
        controller.applyModelChanges()

        #expect(controller.diffViewController === diffView)
        #expect(diffView.language == .swift)
    }

    /// 古い世代の結果は捨てる
    @Test func staleDeliveryIsIgnored() async throws {
        defer { tearDown() }
        let fixture = try makeFixture()
        let (document, _) = try openDiff(fixture)
        let diff = try #require(document.diff)
        let stale = diff.beginLoading()
        _ = diff.beginLoading()
        #expect(!diff.deliver(try await Self.textContent(), generation: stale))
        #expect(diff.loadedContent == nil)
    }

    /// ポップアップで比較対象を変えると計算し直す。同じパスの差分のタブは 1 つ
    @Test func comparisonPopUpRecomputes() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        loader.results[.indexToHead] = .loaded(DiffTabContent(body: .identical))
        let fixture = try makeFixture()
        let (document, controller) = try openDiff(fixture)
        #expect(controller.diffViewController != nil)

        let index = try #require(DiffComparison.allCases.firstIndex(of: .indexToHead))
        controller.comparisonPopUp.selectItem(at: index)
        controller.comparisonChanged(controller.comparisonPopUp)
        controller.applyModelChanges()

        #expect(document.diff?.comparison == .indexToHead)
        #expect(loader.loads.map(\.comparison) == [.workingTreeToIndex, .indexToHead])
        #expect(controller.noticeView != nil)

        // 別の比較で開き直しても、同じタブを使う
        let again = fixture.documents.openDiff(Self.path("a.txt"), comparison: .workingTreeToHead, presentation: .pinned)
        #expect(again === document)
        #expect(fixture.documents.documents.count == 1)
        #expect(document.diff?.comparison == .workingTreeToHead)
    }

    /// 比較対象のポップアップの項目は、どれも選べる。ポップアップの target が `validateMenuItem(_:)` を実装しているので、
    /// そこで false を返すと項目がすべて無効になる（UI テストで見つけた）
    @Test func comparisonPopUpItemsAreEnabled() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        let (_, controller) = try openDiff(fixture)

        let menu = try #require(controller.comparisonPopUp.menu)
        menu.update()
        #expect(menu.items.count == DiffComparison.allCases.count)
        #expect(menu.items.allSatisfy { $0.isEnabled })
    }

    /// 巨大ファイルの案内の「差分を表示」で、閾値を超えて計算し直す
    @Test func largeFileNoticeComputesOnRequest() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = .loaded(DiffTabContent(body: .tooLarge(oldSize: 5_000_000, newSize: 5_000_001)))
        let fixture = try makeFixture()
        let (_, controller) = try openDiff(fixture)
        let notice = try #require(controller.noticeView)
        let button = try #require(notice.actionButton)

        loader.results[.workingTreeToIndex] = try await Self.textContent()
        button.performClick(nil)
        controller.applyModelChanges()

        #expect(loader.loads.last?.allowsLargeFile == true)
        #expect(controller.diffViewController != nil)
        #expect(controller.noticeView == nil)
    }

    /// エディタのタブに未保存の変更があり、作業ツリーを含む比較ならバナーを出す（K8）
    @Test func unsavedBannerFollowsEditorAndComparison() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        loader.results[.indexToHead] = try await Self.textContent()
        let fixture = try makeFixture()
        let file = await fixture.open("a.txt", .pinned)
        let editor = try #require(try fixture.controller(for: file).editor)
        editor.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        #expect(file.hasUnsavedChanges)

        let (_, controller) = try openDiff(fixture)
        let banner = try #require(controller.unsavedBanner)
        #expect(banner.accessibilityIdentifier() == EditorBannerKind.unsavedChangesInDiff.accessibilityIdentifier)

        let index = try #require(DiffComparison.allCases.firstIndex(of: .indexToHead))
        controller.comparisonPopUp.selectItem(at: index)
        controller.comparisonChanged(controller.comparisonPopUp)
        controller.applyModelChanges()
        #expect(controller.unsavedBanner == nil)
    }

    // MARK: - ディスクとの比較のタブ（T51。仕様 ED-04、DF-19）

    /// 未保存の変更のバナーの「比較する」で、ディスクとの比較のタブが開く。比較対象の代わりに見出しを出し、
    /// 未保存の変更のバナーと選んだ変更の操作は出さない。タブバーでは別の識別子と読み上げになる
    @Test func unsavedBannerOpensDiskComparison() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        let file = await fixture.open("a.txt", .pinned)
        let editor = try #require(try fixture.controller(for: file).editor)
        editor.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        let (gitDiff, diffController) = try openDiff(fixture)
        let banner = try #require(diffController.unsavedBanner)
        #expect(banner.actionButtons.map(\.title) == [DiffTabPresentation.compareTitle])

        banner.actionButtons[0].performClick(nil)
        await fixture.documents.waitForPendingDiskComparisons()
        fixture.tabs.applyModelChanges()

        let comparison = try #require(fixture.documents.diskComparisonDocument(at: Self.path("a.txt")))
        #expect(fixture.documents.selected === comparison)
        #expect(comparison !== gitDiff && comparison !== file)
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        #expect(controller.document === comparison)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.diskComparisonTitleField.superview != nil)
        #expect(controller.comparisonPopUp.superview == nil)
        #expect(controller.unsavedBanner == nil)
        #expect(controller.lineOperator == nil)
        let content = try #require(controller.diffViewController?.content)
        #expect(content.oldLines == ["one", "two"])
        #expect(content.newLines == ["Xone", "two"])

        let tabView = try #require(fixture.tabs.tabBar.tabViews.first { $0.item.id == ObjectIdentifier(comparison) })
        #expect(tabView.item.isDiff && tabView.item.isDiskComparison)
        #expect(tabView.accessibilityIdentifier() == EditorTabBarView.diskComparisonTabAccessibilityIdentifierPrefix + "a.txt")
        #expect(tabView.accessibilityLabel() == DiffTabPresentation.diskComparisonTabAccessibilityLabel(name: "a.txt"))
        // 「変更」ナビゲータの並びにないので、計算は Git の受け手に頼まない
        #expect(loader.loads.allSatisfy { $0.path == Self.path("a.txt") && $0.comparison == .workingTreeToIndex })
    }

    /// ディスクとの比較のタブでは、読めなかったときの文言を変える。比較対象のないタブには未保存の変更のバナーを出さない
    @Test func diskComparisonPresentation() throws {
        let failure = DiskComparisonError.editorUnavailable
        guard case .notice(let notice) = DiffTabPresentation.display(of: .failed(failure), title: "a.txt", kind: .diskComparison) else {
            Issue.record("案内にならない")
            return
        }
        #expect(notice.message == DiffTabPresentation.diskComparisonFailureMessage)
        #expect(notice.message != DiffTabPresentation.failureMessage(failure))
        #expect(!DiffTabPresentation.showsUnsavedBanner(comparison: nil, editorHasUnsavedChanges: true))
        #expect(DiffTabPresentation.diskComparisonTitle != DiffTabPresentation.title(of: .workingTreeToIndex))
    }

    /// 差分のタブはエディタのタブと並ぶ。タブバーでは別の識別子と「名前、差分」の読み上げ
    @Test func diffTabSitsBesideEditorTab() async throws {
        defer { tearDown() }
        let fixture = try makeFixture()
        let file = await fixture.open("a.txt", .pinned)
        let (diff, _) = try openDiff(fixture)
        #expect(file !== diff)
        #expect(fixture.documents.document(at: Self.path("a.txt")) === file)
        #expect(fixture.documents.diffDocument(at: Self.path("a.txt")) === diff)
        #expect(fixture.tabs.documentViewControllers.count == 1)

        let tabView = try #require(fixture.tabs.tabBar.tabViews.last)
        #expect(tabView.item.isDiff)
        #expect(tabView.accessibilityIdentifier() == EditorTabBarView.diffTabAccessibilityIdentifierPrefix + "a.txt")
        #expect(tabView.accessibilityLabel() == DiffTabPresentation.tabAccessibilityLabel(name: "a.txt"))
        #expect(fixture.tabs.tabBar.tabViews.first?.item.isDiff == false)
    }

    // MARK: - ワークスペースの外の差分のタブ（T55。計画 2 の K6）

    /// 外のタブは同じ相対パスのエディタに結び付かず、未保存の変更のバナーを出さない。タブバーでは
    /// ファイル名を見出しに、リポジトリのパスと「ワークスペースの外」をツールチップに出し、識別子と読み上げを分ける
    @Test func outsideTabIsNotTiedToTheEditor() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        let file = await fixture.open("a.txt", .pinned)
        let editor = try #require(try fixture.controller(for: file).editor)
        editor.textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        #expect(file.hasUnsavedChanges)

        let location = DiffTabLocation.outsideWorkspace(RepoPath("docs/a.txt"))
        let document = fixture.documents.openDiff(location, comparison: .workingTreeToIndex, presentation: .pinned)
        fixture.tabs.applyModelChanges()
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()

        #expect(document.outsideWorkspacePath == RepoPath("docs/a.txt"))
        #expect(DiffTabViewController.editorDocument(of: document, in: fixture.documents) == nil)
        #expect(controller.unsavedBanner == nil)
        #expect(controller.diffViewController != nil)

        let tabView = try #require(fixture.tabs.tabBar.tabViews.last)
        #expect(tabView.item.isDiff)
        #expect(tabView.item.isOutsideWorkspace)
        #expect(tabView.item.name == "docs/a.txt")
        #expect(tabView.toolTip == DiffTabPresentation.outsideWorkspaceHelp(path: "docs/a.txt"))
        #expect(tabView.accessibilityHelp() == DiffTabPresentation.outsideWorkspaceHelp(path: "docs/a.txt"))
        #expect(tabView.accessibilityIdentifier() == EditorTabBarView.outsideDiffTabAccessibilityIdentifierPrefix + "docs/a.txt")
        #expect(tabView.accessibilityLabel() == DiffTabPresentation.outsideWorkspaceTabAccessibilityLabel(name: "docs/a.txt"))

        // 「比較する」は外のタブでは何もしない（エディタのタブがない）
        let count = fixture.documents.documents.count
        controller.compareWithDisk()
        #expect(fixture.documents.documents.count == count)
    }

    /// 外のタブの読み上げとツールチップは日本語に訳してある
    @Test func outsideTabStringsAreLocalized() throws {
        let bundle = try #require(Bundle.main.path(forResource: "ja", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(bundle.localizedString(forKey: "%@, Diff, Outside Workspace", value: nil, table: nil) == "%@、差分、ワークスペースの外")
        #expect(bundle.localizedString(forKey: "%@ — Outside Workspace", value: nil, table: nil) == "%@ — ワークスペースの外")
    }

    /// 閉じると計算を止める
    @Test func closingDiffTabCancelsLoading() throws {
        defer { tearDown() }
        let fixture = try makeFixture()
        let (document, _) = try openDiff(fixture)
        fixture.documents.close(document)
        fixture.tabs.applyModelChanges()
        #expect(loader.cancelCount >= 1)
        #expect(fixture.tabs.selectedDiffTabViewController == nil)
    }

    // MARK: - 表示メニュー（T42 の切り替えを差分のタブから届ける）

    @Test func layoutToggleIsForwardedToDiffView() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        let (_, controller) = try openDiff(fixture)
        let diffView = try #require(controller.diffViewController)
        let before = diffView.layout

        let item = NSMenuItem(title: "", action: #selector(DiffTabViewController.toggleDiffLayout(_:)), keyEquivalent: "")
        #expect(controller.validateMenuItem(item))
        controller.toggleDiffLayout(item)
        #expect(diffView.layout != before)
    }

    // MARK: - 設定（T52。SET-04）

    /// 差分ビューは、作るときに設定の既定のレイアウト、文脈行数、行内差分の粒度で始まる
    @Test(arguments: DiffLayout.allCases)
    func diffViewStartsWithTheSettings(layout: DiffLayout) async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        fixture.settings.diffLayout = layout
        fixture.settings.diffContextLines = 7
        fixture.settings.inlineDiffGranularity = .character
        let (_, controller) = try openDiff(fixture)
        let diffView = try #require(controller.diffViewController)
        #expect(diffView.layout == layout)
        #expect(diffView.contextLineCount == 7)
        #expect(diffView.inlineGranularity == .character)
    }

    /// 文脈行数と粒度の変更は開いている差分ビューに届く。既定のレイアウトの変更は開いている差分ビューを変えない
    @Test func settingsChangesReachTheOpenDiffView() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        let (_, controller) = try openDiff(fixture)
        let diffView = try #require(controller.diffViewController)
        #expect(diffView.layout == .sideBySide)
        #expect(diffView.contextLineCount == 3)

        fixture.settings.diffContextLines = 0
        fixture.settings.inlineDiffGranularity = .character
        fixture.settings.diffLayout = .inline
        await yieldUntil { diffView.contextLineCount == 0 && diffView.inlineGranularity == .character }
        #expect(diffView.layout == .sideBySide)
    }

    /// 差分ビューはエディタの折り返しの設定で始まり、設定の変更に従う。表示メニューで切り替えた後は従わない（T79。DF-20、SET-03）
    @Test func wrapSettingReachesTheDiffViewUntilToggledFromTheMenu() async throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = try await Self.textContent()
        let fixture = try makeFixture()
        fixture.settings.wrapsLines = false
        let (_, controller) = try openDiff(fixture)
        let diffView = try #require(controller.diffViewController)
        #expect(!diffView.wrapsLines)

        fixture.settings.wrapsLines = true
        await yieldUntil { diffView.wrapsLines }
        #expect(diffView.wrapsLines)

        diffView.toggleLineWrapping(nil)
        #expect(!diffView.wrapsLines)
        fixture.settings.wrapsLines = false
        controller.applyDiffSettings()
        fixture.settings.wrapsLines = true
        controller.applyDiffSettings()
        #expect(!diffView.wrapsLines)
    }

    /// 次・前のファイルへ移ったときの変更は、差分を出したときに見せる。出した後なら、すぐに見せる。案内を出したら捨てる（T45）
    @Test func revealChangeWaitsForTheDiff() async throws {
        defer { tearDown() }
        let fixture = try makeFixture()
        let (document, controller) = try openDiff(fixture)
        controller.revealChange(.last)
        #expect(controller.pendingLanding == .last)
        #expect(controller.visibleDiffViewController == nil)
        #expect(controller.moveToChange(.next) == nil)

        let generation = try #require(document.diff).beginLoading()
        let content = try await Self.textContent(old: "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n", new: "A\nb\nc\nd\ne\nf\ng\nh\ni\nJ\n")
        #expect(try #require(document.diff).deliver(content, generation: generation))
        controller.applyModelChanges()
        #expect(controller.pendingLanding == nil)
        let diffView = try #require(controller.visibleDiffViewController)
        let changes = diffView.rows.changeRows
        #expect(changes.count == 2)
        #expect(diffView.tableView.selectedRowIndexes == IndexSet(integersIn: changes[1]))
        // 最後の変更の次はファイルの端
        #expect(controller.canMoveToChange(.next) == false)
        #expect(controller.moveToChange(.next) == false)
        #expect(controller.moveToChange(.previous) == true)
        #expect(diffView.tableView.selectedRowIndexes == IndexSet(integersIn: changes[0]))

        controller.revealChange(.last)
        #expect(diffView.tableView.selectedRowIndexes == IndexSet(integersIn: changes[1]))

        // 比べ直して案内になったら、頼んだ変更は捨てる
        let reloaded = try #require(document.diff).beginLoading()
        #expect(try #require(document.diff).deliver(.loaded(DiffTabContent(body: .identical)), generation: reloaded))
        controller.applyModelChanges()
        controller.revealChange(.first)
        #expect(controller.pendingLanding == nil)
        #expect(controller.visibleDiffViewController == nil)
        #expect(controller.moveToChange(.next) == false)
    }

    @Test func layoutToggleIsDisabledWithoutTextDiff() throws {
        defer { tearDown() }
        loader.results[.workingTreeToIndex] = .loaded(DiffTabContent(body: .identical))
        let fixture = try makeFixture()
        let (_, controller) = try openDiff(fixture)
        let item = NSMenuItem(title: "", action: #selector(DiffTabViewController.toggleDiffLayout(_:)), keyEquivalent: "")
        #expect(!controller.validateMenuItem(item))
    }
}
