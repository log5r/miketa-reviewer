import AppKit
import DiffCore
import Foundation
import GitKit
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// コメントを消す確認の代わり。シートを出さずに決めた答えを返す
@MainActor
final class FakeReviewCommentPrompter: ReviewCommentPrompting {
    var answer = true
    private(set) var count = 0

    func confirmDeleteComment(on window: NSWindow) async -> Bool {
        count += 1
        return answer
    }
}

/// レビューコメントの下書きと差分のコメントの行（T71。設計書 2.5 の「レビューコメント」、8.2 の「コメントの行」。仕様 RV-02、DF-16）
@MainActor
final class ReviewCommentTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []
    private let loader = FakeDiffLoader()
    private let prompter = FakeReviewCommentPrompter()

    /// 20 行の中で 2 行目と 17 行目を変えた差分
    private static let old = (1...20).map { "line \($0)\n" }.joined()
    private static let new = old.replacingOccurrences(of: "line 2\n", with: "LINE 2\n").replacingOccurrences(of: "line 17\n", with: "LINE 17\nadded\n")

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "ReviewCommentTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private static func content() async throws -> DiffDocumentContent {
        let content = try await DiffViewContent.make(title: "a.txt", old: old, new: new)
        return .loaded(DiffTabContent(
            body: .text(TextDiff(diff: content.diff, oldLines: content.oldLines, newLines: content.newLines)), editBasis: nil
        ))
    }

    /// 差分のタブを開いて差分を出す。`withComments` が偽なら下書きを渡さない
    private func openDiff(
        layout: DiffLayout = .sideBySide, withComments: Bool = true, presentation: FileOpenRequest.Presentation = .pinned
    ) async throws -> (EditorTabsFixture, DiffTabViewController, DiffViewController) {
        let fixture = try EditorTabsFixture(files: ["a.txt": Data(Self.new.utf8)], in: temporaryDirectory)
        fixtures.append(fixture)
        fixture.settings.diffLayout = layout
        fixture.documents.diffLoader = loader
        fixture.tabs.reviewComments = withComments ? fixture.session.reviewComments : nil
        fixture.tabs.reviewCommentPrompter = prompter
        loader.results[.workingTreeToIndex] = try await Self.content()
        loader.results[.indexToHead] = try await Self.content()
        fixture.documents.openDiff(WorkspacePath("a.txt")!, comparison: .workingTreeToIndex, presentation: presentation)
        fixture.tabs.applyModelChanges()
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let diffView = try #require(controller.visibleDiffViewController)
        diffView.tableView.layoutSubtreeIfNeeded()
        return (fixture, controller, diffView)
    }

    /// 行の位置
    private static func row(_ diffView: DiffViewController, _ row: DiffRow) throws -> Int {
        try #require(diffView.rows.rows.firstIndex(of: row))
    }

    private static func commentCell(_ diffView: DiffViewController, id: Int) throws -> DiffCommentCellView {
        let row = try #require(diffView.commentRow(id))
        return try #require(diffView.tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? DiffCommentCellView)
    }

    /// 書いている状態のコメントに文字を入れる（入力欄に打ったのと同じ知らせを送る）
    private static func type(_ text: String, into cell: DiffCommentCellView) {
        cell.textView.string = text
        cell.textDidChange(Notification(name: NSText.didChangeNotification, object: cell.textView))
    }

    /// 2 行目（並列の変更の行）にコメントを足す
    private func addComment(_ body: String, to diffView: DiffViewController) throws {
        let row = try Self.row(diffView, .pair(old: 1, new: 1))
        diffView.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        #expect(diffView.beginComment())
        Self.type(body, into: try Self.commentCell(diffView, id: DiffCommentItem.composerID))
        diffView.saveComment(DiffCommentItem.composerID)
    }

    @Test func writingInAPreviewSurvivesOpeningAnotherFile() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff(presentation: .preview)
        #expect(controller.document.isPreview)
        #expect(diffView.beginComment(rows: [.pair(old: 1, new: 1)], column: .right))
        Self.type("First line\nstill writing", into: try Self.commentCell(diffView, id: DiffCommentItem.composerID))
        fixture.documents.openDiff(WorkspacePath("b.txt")!, comparison: .workingTreeToIndex, presentation: .preview)
        fixture.tabs.applyModelChanges()
        let reopened = fixture.documents.openDiff(WorkspacePath("a.txt")!, comparison: .workingTreeToIndex, presentation: .preview)
        fixture.tabs.applyModelChanges()
        #expect(reopened === controller.document)
        #expect(!reopened.isPreview)
        #expect(diffView.commentDrafts[DiffCommentItem.composerID] == "First line\nstill writing")
        #expect(fixture.session.reviewComments.drafts.isEmpty)
    }

    // MARK: - 側と行

    @Test func targetFollowsTheClickedColumnAndTheSelectedLines() {
        let rows: [DiffRow] = [.context(old: 0, new: 0), .pair(old: 1, new: 1), .pair(old: 2, new: nil)]
        #expect(DiffCommentPresentation.target(of: rows, layout: .sideBySide, column: .right)?.side == .new)
        #expect(DiffCommentPresentation.target(of: rows, layout: .sideBySide, column: .right)?.lines == 0...1)
        #expect(DiffCommentPresentation.target(of: rows, layout: .sideBySide, column: .left)?.side == .old)
        #expect(DiffCommentPresentation.target(of: rows, layout: .sideBySide, column: .left)?.lines == 0...2)
        // インラインでは列を見ない
        #expect(DiffCommentPresentation.target(of: rows, layout: .inline, column: .left)?.side == .new)
        // 削除の行だけなら旧側
        #expect(DiffCommentPresentation.target(of: [.removed(old: 4), .removed(old: 6)], layout: .inline, column: nil)?.side == .old)
        #expect(DiffCommentPresentation.target(of: [.removed(old: 4), .removed(old: 6)], layout: .inline, column: nil)?.lines == 4...6)
        // 内容の行がなければ付けられない
        #expect(DiffCommentPresentation.target(of: [.fileHeader, .comment(3)], layout: .sideBySide, column: nil) == nil)
    }

    @Test func titlesNameTheSideAndLines() {
        // 行は 1 始まりで出す
        #expect(DiffCommentPresentation.title(side: .new, lines: 11...13).contains("12"))
        #expect(DiffCommentPresentation.title(side: .new, lines: 11...13).contains("14"))
        #expect(!DiffCommentPresentation.title(side: .new, lines: 11...13).contains("11"))
        #expect(DiffCommentPresentation.title(side: .old, lines: 4...4) != DiffCommentPresentation.title(side: .new, lines: 4...4))
    }

    // MARK: - 付ける

    @Test func addingACommentSavesADraftAndShowsItsRow() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        let comments = fixture.session.reviewComments
        #expect(diffView.commentsEnabled)
        #expect(diffView.tableView.menu != nil)

        // 行を選んでいなければ付けられない
        #expect(!diffView.canBeginComment)
        let row = try Self.row(diffView, .pair(old: 1, new: 1))
        diffView.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        #expect(diffView.canBeginComment)
        #expect(diffView.beginComment())
        // 選んだ行の直後に、書いている状態の行を出す
        #expect(diffView.rows.rows[row + 1] == .comment(DiffCommentItem.composerID))
        let cell = try Self.commentCell(diffView, id: DiffCommentItem.composerID)
        #expect(cell.isEditing)
        #expect(!cell.saveButton.isEnabled)
        // 空白だけでは足さない
        Self.type("  \n", into: cell)
        diffView.saveComment(DiffCommentItem.composerID)
        #expect(comments.drafts.isEmpty)
        #expect(diffView.commentComposer != nil)

        Self.type("Rename this.", into: cell)
        #expect(cell.saveButton.isEnabled)
        diffView.saveComment(DiffCommentItem.composerID)
        let draft = try #require(comments.drafts.first)
        #expect(draft.side == .new)
        #expect(draft.lines == 1...1)
        #expect(draft.excerpt == ["LINE 2"])
        #expect(draft.body == "Rename this.")
        #expect(draft.source == .diff(.workspace(WorkspacePath("a.txt")!), .workingTreeToIndex))
        #expect(diffView.commentComposer == nil)
        #expect(diffView.rows.rows[row + 1] == .comment(draft.id.rawValue))
        #expect(!diffView.rows.rows.contains(.comment(DiffCommentItem.composerID)))
        let saved = try Self.commentCell(diffView, id: draft.id.rawValue)
        #expect(!saved.isEditing)
        #expect(saved.bodyLabel.stringValue == "Rename this.")
        #expect(controller.commentSource == draft.source)
    }

    @Test func beginningAgainKeepsTheTextBeingWritten() async throws {
        defer { tearDown() }
        let (_, _, diffView) = try await openDiff()
        let row = try Self.row(diffView, .pair(old: 1, new: 1))
        diffView.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        #expect(diffView.beginComment())
        Self.type("draft", into: try Self.commentCell(diffView, id: DiffCommentItem.composerID))
        // 別の行を選んで付け直しても、今の入力を捨てない
        let other = try Self.row(diffView, .pair(old: 16, new: 16))
        diffView.tableView.selectRowIndexes(IndexSet(integer: other), byExtendingSelection: false)
        #expect(diffView.beginComment())
        #expect(diffView.commentDrafts[DiffCommentItem.composerID] == "draft")
        #expect(diffView.commentComposer?.lines == 1...1)
        // 取りやめると行を消す
        diffView.cancelComment(DiffCommentItem.composerID)
        #expect(diffView.commentComposer == nil)
        #expect(!diffView.rows.rows.contains(.comment(DiffCommentItem.composerID)))
    }

    @Test func leftColumnCommentsOnTheOldSide() async throws {
        defer { tearDown() }
        let (fixture, _, diffView) = try await openDiff()
        let row = try Self.row(diffView, .pair(old: 1, new: 1))
        diffView.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        diffView.lastClickedColumn = .left
        #expect(diffView.beginComment())
        Self.type("Why?", into: try Self.commentCell(diffView, id: DiffCommentItem.composerID))
        diffView.saveComment(DiffCommentItem.composerID)
        let draft = try #require(fixture.session.reviewComments.drafts.first)
        #expect(draft.side == .old)
        #expect(draft.excerpt == ["line 2"])
    }

    @Test func tabsWithoutDraftsCannotComment() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff(withComments: false)
        #expect(controller.commentSource == nil)
        #expect(!diffView.commentsEnabled)
        let row = try Self.row(diffView, .pair(old: 1, new: 1))
        diffView.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        #expect(!diffView.canBeginComment)
        #expect(!diffView.beginComment())
        // 操作もコメントもなければコンテキストメニューを出さない
        #expect(diffView.tableView.menu == nil)
    }

    @Test func contextMenuOffersAddComment() async throws {
        defer { tearDown() }
        let (_, _, diffView) = try await openDiff()
        let menu = try #require(diffView.tableView.menu)
        diffView.menuNeedsUpdate(menu)
        let item = try #require(menu.items.first { $0.action == #selector(DiffViewController.addCommentFromMenu(_:)) })
        #expect(item.title == DiffCommentPresentation.addCommentTitle)
        #expect(diffView.contextCommentRows(clickedRow: try Self.row(diffView, .pair(old: 1, new: 1))) == [.pair(old: 1, new: 1)])
    }

    // MARK: - 直す、消す

    @Test func editingReplacesTheBodyAndBlankEditsRevert() async throws {
        defer { tearDown() }
        let (fixture, _, diffView) = try await openDiff()
        try addComment("First", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id)

        diffView.editComment(id.rawValue)
        let cell = try Self.commentCell(diffView, id: id.rawValue)
        #expect(cell.isEditing)
        #expect(cell.textView.string == "First")
        Self.type("Second", into: cell)
        diffView.saveComment(id.rawValue)
        #expect(fixture.session.reviewComments.comment(id)?.body == "Second")
        #expect(try !Self.commentCell(diffView, id: id.rawValue).isEditing)

        // 空白だけにしたら元に戻す（消さない）
        diffView.editComment(id.rawValue)
        Self.type(" ", into: try Self.commentCell(diffView, id: id.rawValue))
        diffView.saveComment(id.rawValue)
        #expect(fixture.session.reviewComments.comment(id)?.body == "Second")
        #expect(diffView.commentDrafts[id.rawValue] == nil)
    }

    @Test func deletingAsksFirst() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        fixture.window.makeKeyAndOrderFront(nil)
        defer { fixture.window.orderOut(nil) }
        try addComment("Remove me", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id)

        prompter.answer = false
        diffView.deleteComment(id.rawValue)
        await controller.commentDeletionTask?.value
        #expect(prompter.count == 1)
        #expect(fixture.session.reviewComments.comment(id) != nil)

        prompter.answer = true
        diffView.deleteComment(id.rawValue)
        await controller.commentDeletionTask?.value
        #expect(fixture.session.reviewComments.drafts.isEmpty)
        #expect(diffView.commentRow(id.rawValue) == nil)
    }

    @Test func draftsRemovedElsewhereLeaveTheDiff() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        try addComment("Gone", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id)
        fixture.session.reviewComments.remove(id)
        controller.updateComments()
        #expect(diffView.commentRow(id.rawValue) == nil)
    }

    // MARK: - 比較と内容

    @Test func commentsBelongToTheirComparison() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        try addComment("Index side", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id)

        fixture.documents.setComparison(.indexToHead, of: controller.document)
        controller.applyModelChanges()
        #expect(diffView.commentRow(id.rawValue) == nil)

        fixture.documents.setComparison(.workingTreeToIndex, of: controller.document)
        controller.applyModelChanges()
        #expect(diffView.commentRow(id.rawValue) != nil)
    }

    /// 書いている途中に比較を切り替えても、その入力を新しい比較に付けない。元の比較に戻ると入力が戻る
    @Test func unfinishedCommentsStayWithTheirComparison() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        try addComment("Saved", to: diffView)
        let saved = try #require(fixture.session.reviewComments.drafts.first?.id).rawValue
        let row = try Self.row(diffView, .pair(old: 16, new: 16))
        diffView.tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        #expect(diffView.beginComment())
        Self.type("Unfinished", into: try Self.commentCell(diffView, id: DiffCommentItem.composerID))
        diffView.editComment(saved)
        Self.type("Edited", into: try Self.commentCell(diffView, id: saved))

        fixture.documents.setComparison(.indexToHead, of: controller.document)
        controller.applyModelChanges()
        #expect(diffView.commentComposer == nil)
        #expect(diffView.commentDrafts.isEmpty)
        #expect(!diffView.rows.rows.contains(.comment(DiffCommentItem.composerID)))
        // 新しい比較に付けようとしても、書きかけは残っていない
        diffView.saveComment(DiffCommentItem.composerID)
        #expect(fixture.session.reviewComments.drafts.count == 1)

        fixture.documents.setComparison(.workingTreeToIndex, of: controller.document)
        controller.applyModelChanges()
        #expect(diffView.commentComposer?.lines == 16...16)
        #expect(diffView.commentDrafts[DiffCommentItem.composerID] == "Unfinished")
        #expect(diffView.commentDrafts[saved] == "Edited")
        #expect(try Self.commentCell(diffView, id: DiffCommentItem.composerID).textView.string == "Unfinished")
        diffView.saveComment(DiffCommentItem.composerID)
        let added = try #require(fixture.session.reviewComments.drafts.last)
        #expect(added.source == .diff(.workspace(WorkspacePath("a.txt")!), .workingTreeToIndex))
        #expect(added.excerpt == ["LINE 17"])
    }

    @Test func commentsSurviveLayoutChangesAndExpansion() async throws {
        defer { tearDown() }
        let (fixture, _, diffView) = try await openDiff()
        try addComment("Keep", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id).rawValue
        diffView.layout = .inline
        let inlineRow = try #require(diffView.commentRow(id))
        // インラインでは新側の 2 行目（追加の行）の直後
        #expect(diffView.rows.rows[inlineRow - 1] == .added(new: 1))
        diffView.layout = .sideBySide
        #expect(diffView.commentRow(id) != nil)
        // 展開しても識別子は変わらない
        if let gap = diffView.rows.rows.compactMap({ row -> DiffGap? in if case .collapsed(let gap) = row { gap } else { nil } }).first {
            diffView.expand(gap, .all)
        }
        #expect(diffView.commentRow(id) != nil)
    }

    // MARK: - 高さ

    @Test func commentRowsAreTallerForLongerBodies() async throws {
        defer { tearDown() }
        let (fixture, _, diffView) = try await openDiff()
        try addComment("Short", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id).rawValue
        let row = try #require(diffView.commentRow(id))
        let short = diffView.tableView(diffView.tableView, heightOfRow: row)
        #expect(short > diffView.tableView.rowHeight)
        #expect(diffView.tableView(diffView.tableView, heightOfRow: row - 1) == diffView.tableView.rowHeight)

        let long = Array(repeating: "A long sentence that wraps across the width of the diff.", count: 12).joined(separator: " ")
        diffView.editComment(id)
        Self.type(long, into: try Self.commentCell(diffView, id: id))
        diffView.saveComment(id)
        let tall = diffView.tableView(diffView.tableView, heightOfRow: row)
        #expect(tall > short)
        #expect(diffView.tableView.rect(ofRow: row).height == tall)

        // 幅を狭めると測り直す
        fixture.window.setContentSize(NSSize(width: 420, height: 500))
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        #expect(diffView.tableView(diffView.tableView, heightOfRow: row) > tall)
    }

    @Test func commentHeightMatchesTheLayout() {
        let width: CGFloat = 600
        let body = "One\nTwo\nThree"
        let height = DiffCommentCellView.height(body: body, editing: false, width: width)
        let cell = DiffCommentCellView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        cell.configure(title: "Title", body: body, editingText: nil)
        cell.layoutSubtreeIfNeeded()
        // 本文が枠の中に収まる
        #expect(cell.bodyLabel.frame.maxY <= height - DiffCommentCellView.Metrics.outer.bottom - DiffCommentCellView.Metrics.padding + 0.5)
        #expect(cell.bodyLabel.frame.height >= DiffCommentCellView.bodyHeight(body, width: DiffCommentCellView.contentWidth(inRowWidth: width)))
        let editing = DiffCommentCellView.height(body: body, editing: true, width: width)
        cell.frame.size.height = editing
        cell.configure(title: "Title", body: body, editingText: body)
        cell.layoutSubtreeIfNeeded()
        #expect(cell.saveButton.frame.maxY <= editing - DiffCommentCellView.Metrics.outer.bottom)
        #expect(cell.bodyLabel.isHidden)
        #expect(!cell.textScrollView.isHidden)
    }

    // MARK: - 下書きの一覧

    @Test func draftsButtonShowsTheCount() {
        let comments = ReviewComments()
        let model = AgentPanelModel(area: nil, hosting: nil, isTrusted: { true }, isRepository: { true })
        let panel = AgentPanelViewController(model: model, reviewComments: comments)
        panel.view.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        panel.view.layoutSubtreeIfNeeded()
        #expect(panel.reviewDraftsButton.isHidden)

        let source = ReviewCommentSource.diskComparison(WorkspacePath("a.txt")!)
        comments.add(source: source, side: .new, lines: 0...0, excerpt: ["x"], body: "One")
        comments.add(source: source, side: .new, lines: 2...3, excerpt: ["y", "z"], body: "Two")
        panel.updateReviewDraftsButton()
        #expect(!panel.reviewDraftsButton.isHidden)
        #expect(panel.reviewDraftsButton.title == ReviewDraftsPresentation.buttonTitle(count: 2))
        #expect(panel.reviewDraftsButton.accessibilityIdentifier() == AgentPanelViewController.reviewDraftsButtonAccessibilityIdentifier)

        for draft in comments.drafts {
            comments.remove(draft.id)
        }
        panel.updateReviewDraftsButton()
        #expect(panel.reviewDraftsButton.isHidden)
    }

    @Test func draftsListOpensAndDeletes() throws {
        let comments = ReviewComments()
        let source = ReviewCommentSource.diskComparison(WorkspacePath("dir/a.txt")!)
        let first = try #require(comments.add(source: source, side: .new, lines: 0...0, excerpt: ["x"], body: "First line\nmore"))
        let second = try #require(comments.add(source: source, side: .old, lines: 3...4, excerpt: ["y", "z"], body: "Second"))
        let list = ReviewDraftsViewController(reviewComments: comments)
        var opened: [ReviewCommentID] = []
        var deleted: [ReviewCommentID] = []
        list.onOpen = { opened.append($0) }
        list.onDelete = { deleted.append($0) }
        _ = list.view
        #expect(list.tableView.numberOfRows == 2)
        #expect(list.selectedComment?.id == first.id)
        #expect(ReviewDraftsPresentation.summary(of: first) == "First line")
        #expect(ReviewDraftsPresentation.place(of: first).hasPrefix("a.txt"))
        #expect(list.tableView.accessibilityIdentifier() == ReviewDraftsViewController.listAccessibilityIdentifier)

        list.tableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        list.openSelected(nil)
        list.deleteSelected(nil)
        #expect(opened == [second.id])
        #expect(deleted == [second.id])

        comments.remove(second.id)
        list.reload()
        #expect(list.tableView.numberOfRows == 1)
    }

    // MARK: - 下書きのコメントを開く

    @Test func openingADraftRevealsItsRow() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        try addComment("Look here", to: diffView)
        let id = try #require(fixture.session.reviewComments.drafts.first?.id)
        controller.revealComment(id) { _ in Issue.record("Expected a matching diff row") }
        #expect(controller.pendingCommentReveal == nil)
        // 差分をまだ出していなければ、出したときに見せる
        let loaded = loader.results[.indexToHead]
        loader.results[.indexToHead] = nil
        fixture.documents.setComparison(.indexToHead, of: controller.document)
        controller.applyModelChanges()
        controller.revealComment(id) { _ in Issue.record("Expected a matching diff row") }
        #expect(controller.pendingCommentReveal?.id == id)
        loader.results[.indexToHead] = loaded
        fixture.documents.reloadDiff(controller.document)
        controller.applyModelChanges()
        #expect(controller.pendingCommentReveal == nil)
        #expect(diffView.commentItem(id.rawValue)?.body == "Look here")
        #expect(fixture.session.reviewComments.comment(id)?.source == .diff(.workspace(WorkspacePath("a.txt")!), .workingTreeToIndex))
    }

    @Test func revealingAnotherStagedCommentPreservesUnfinishedEdits() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        let comments = fixture.session.reviewComments
        try addComment("First", to: diffView)
        try addComment("Second", to: diffView)
        let first = try #require(comments.drafts.first?.id)
        let second = try #require(comments.drafts.last?.id)

        fixture.documents.setComparison(.indexToHead, of: controller.document)
        controller.revealComment(first) { _ in Issue.record("Expected the first staged comment") }
        diffView.editComment(first.rawValue)
        Self.type("Still editing", into: try Self.commentCell(diffView, id: first.rawValue))
        controller.revealComment(second) { _ in Issue.record("Expected the second staged comment") }
        #expect(diffView.commentRow(second.rawValue) != nil)
        #expect(diffView.commentDrafts[first.rawValue] == "Still editing")
        fixture.documents.setComparison(.workingTreeToIndex, of: controller.document)
        controller.applyModelChanges()
        #expect(diffView.commentDrafts[first.rawValue] == nil)
        fixture.documents.setComparison(.indexToHead, of: controller.document)
        controller.revealComment(first) { _ in Issue.record("Expected the first staged comment") }
        #expect(try Self.commentCell(diffView, id: first.rawValue).textView.string == "Still editing")
        #expect(comments.comment(first)?.body == "First")
        diffView.saveComment(first.rawValue)
        #expect(comments.comment(first)?.body == "Still editing")
        #expect(comments.comment(second)?.body == "Second")
    }

    @Test func changedLinesShowTheSavedExcerpt() async throws {
        defer { tearDown() }
        let (fixture, controller, _) = try await openDiff()
        let source = try #require(controller.commentSource)
        let draft = try #require(fixture.session.reviewComments.add(source: source, side: .new, lines: 1...1,
            excerpt: ["original text"], body: "Review this"))
        var fallback: ReviewComment?
        controller.revealComment(draft.id) { fallback = $0 }
        let alert = ReviewCommentAlert.makeSavedExcerptAlert(try #require(fallback))
        let scroll = try #require(alert.accessoryView as? NSScrollView)
        let text = try #require(scroll.documentView as? NSTextView)
        #expect(text.string.contains("original text"))
        #expect(text.string.contains("Review this"))
    }
}
