import AppKit
import DiffCore
import Foundation
import GitKit
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 選んだ変更の操作の代わり。呼ばれた引数を残し、決めた結果を返す
@MainActor
final class FakeDiffLineOperator: DiffLineOperating {
    struct Call: Equatable {
        var operation: DiffLineOperation
        var basis: DiffEditBasis
        var selection: IndexEdit.Selection
        var order: IndexEdit.LineOrder
    }

    private(set) var calls: [Call] = []
    /// 投げるエラー。nil なら成功する
    var error: (any Error)?
    var snapshot: Snapshot?

    func apply(
        _ operation: DiffLineOperation, to diff: FileDiff, basis: DiffEditBasis,
        selection: IndexEdit.Selection, order: IndexEdit.LineOrder
    ) async throws -> Snapshot? {
        calls.append(Call(operation: operation, basis: basis, selection: selection, order: order))
        if let error { throw error }
        return snapshot
    }
}

/// 確認と知らせの代わり。シートを出さずに決めた答えを返す
@MainActor
final class FakeChangesPrompter: ChangesPrompting {
    var answer = true
    private(set) var confirmations: [ChangesPresentation.DiscardConfirmation] = []
    private(set) var notices: [ChangesPresentation.DiscardConfirmation] = []

    func confirmDiscard(_ confirmation: ChangesPresentation.DiscardConfirmation, on window: NSWindow) async -> Bool {
        confirmations.append(confirmation)
        return answer
    }

    func inform(_ notice: ChangesPresentation.DiscardConfirmation, on window: NSWindow) async {
        notices.append(notice)
    }
}

/// ハンク・行単位のステージ、アンステージ、破棄（T46。設計書 8.2 の「ステージ、アンステージ、破棄」。仕様 DF-15、GIT-03、NFR-06）
@MainActor
final class DiffLineOperationTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []
    private let loader = FakeDiffLoader()
    private let lineOperator = FakeDiffLineOperator()
    private let prompter = FakeChangesPrompter()

    /// 20 行の中で 2 行目と 17 行目を変えた差分（ハンクは 2 つ）
    private static let old = (1...20).map { "line \($0)\n" }.joined()
    private static let new = old.replacingOccurrences(of: "line 2\n", with: "LINE 2\n").replacingOccurrences(of: "line 17\n", with: "LINE 17\nadded\n")

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "DiffLineOperationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private static func basis(_ comparison: DiffComparison) -> DiffEditBasis {
        DiffEditBasis(
            path: RepoPath("a.txt"), comparison: comparison, indexID: ObjectID(hex: String(repeating: "2", count: 40))!,
            oldExists: true, newExists: true, isUntracked: false
        )
    }

    private static func content(basis: DiffEditBasis?) async throws -> DiffDocumentContent {
        let content = try await DiffViewContent.make(title: "a.txt", old: old, new: new)
        return .loaded(DiffTabContent(
            body: .text(TextDiff(diff: content.diff, oldLines: content.oldLines, newLines: content.newLines)),
            editBasis: basis
        ))
    }

    /// 差分のタブを開き、`basis` の前提の差分を出す
    private func openDiff(
        comparison: DiffComparison = .workingTreeToIndex, basis: DiffEditBasis?? = nil, withOperator: Bool = true
    ) async throws -> (EditorTabsFixture, DiffTabViewController, DiffViewController) {
        let fixture = try EditorTabsFixture(files: ["a.txt": Data(Self.new.utf8)], in: temporaryDirectory)
        fixtures.append(fixture)
        fixture.documents.diffLoader = loader
        fixture.tabs.diffLineOperator = withOperator ? lineOperator : nil
        fixture.tabs.diffPrompter = prompter
        loader.results[comparison] = try await Self.content(basis: basis ?? Self.basis(comparison))
        fixture.documents.openDiff(WorkspacePath("a.txt")!, comparison: comparison, presentation: .pinned)
        fixture.tabs.applyModelChanges()
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let diffView = try #require(controller.visibleDiffViewController)
        diffView.tableView.layoutSubtreeIfNeeded()
        return (fixture, controller, diffView)
    }

    private static func hunkRows(of diffView: DiffViewController) -> [Int] {
        diffView.rows.rows.indices.filter { if case .hunkHeader = diffView.rows.rows[$0] { true } else { false } }
    }

    private static func headerCell(_ diffView: DiffViewController, row: Int) throws -> DiffHeaderCellView {
        try #require(diffView.tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? DiffHeaderCellView)
    }

    private static func visibleButtons(_ cell: DiffHeaderCellView) -> Set<DiffLineOperation> {
        Set(cell.operationButtons.filter { !$0.value.isHidden }.keys)
    }

    private static func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "", action: action, keyEquivalent: "")
    }

    // MARK: - 比較対象ごとの有効・無効

    /// ハンク見出しのボタンは、作業ツリー対インデックスでステージと破棄、インデックス対 HEAD でアンステージだけ。
    /// 作業ツリー対 HEAD、前提がない差分、受け手がないときは出さない
    @Test(arguments: [
        (DiffComparison.workingTreeToIndex, Set<DiffLineOperation>([.stage, .discard])),
        (DiffComparison.indexToHead, Set<DiffLineOperation>([.unstage])),
        (DiffComparison.workingTreeToHead, Set<DiffLineOperation>()),
    ])
    func hunkButtonsFollowTheComparison(comparison: DiffComparison, expected: Set<DiffLineOperation>) async throws {
        defer { tearDown() }
        let (_, _, diffView) = try await openDiff(comparison: comparison)
        let rows = Self.hunkRows(of: diffView)
        #expect(rows.count == 2)
        for row in rows {
            #expect(Self.visibleButtons(try Self.headerCell(diffView, row: row)) == expected)
        }
        // ファイル見出しには出さない
        let fileHeader = try Self.headerCell(diffView, row: 0)
        #expect(Self.visibleButtons(fileHeader).isEmpty)
    }

    @Test func noButtonsWithoutBasisOrOperator() async throws {
        defer { tearDown() }
        let (_, withoutBasis, noBasisView) = try await openDiff(basis: .some(nil))
        #expect(Self.visibleButtons(try Self.headerCell(noBasisView, row: Self.hunkRows(of: noBasisView)[0])).isEmpty)
        #expect(!withoutBasis.canPerform(.stage))

        let (_, withoutOperator, noOperatorView) = try await openDiff(withOperator: false)
        #expect(Self.visibleButtons(try Self.headerCell(noOperatorView, row: Self.hunkRows(of: noOperatorView)[0])).isEmpty)
        #expect(!withoutOperator.canPerform(.stage))
    }

    /// 「ソース管理」のメニューの項目は、比較対象で使え、変更の行を選んでいるときだけ有効
    @Test func menuItemsNeedChangedRowsAndAnAvailableOperation() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff()
        let stage = Self.menuItem(#selector(DiffTabViewController.stageSelectedChanges(_:)))
        let unstage = Self.menuItem(#selector(DiffTabViewController.unstageSelectedChanges(_:)))
        let discard = Self.menuItem(#selector(DiffTabViewController.discardSelectedChanges(_:)))
        #expect(!controller.validateMenuItem(stage))

        // 文脈の行だけ
        let context = try #require(diffView.rows.rows.firstIndex { if case .context = $0 { true } else { false } })
        diffView.tableView.selectRowIndexes(IndexSet(integer: context), byExtendingSelection: false)
        #expect(!controller.validateMenuItem(stage))

        let changed = try #require(diffView.rows.changeRows.first?.first)
        diffView.tableView.selectRowIndexes(IndexSet(integer: changed), byExtendingSelection: false)
        #expect(controller.validateMenuItem(stage))
        #expect(controller.validateMenuItem(discard))
        #expect(!controller.validateMenuItem(unstage))
    }

    // MARK: - 選択から作る要求

    /// ハンクのボタンは、そのハンクのすべての変更を渡す
    @Test func hunkButtonPassesTheWholeHunk() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff()
        let row = Self.hunkRows(of: diffView)[1]
        let cell = try Self.headerCell(diffView, row: row)
        try #require(cell.operationButtons[.stage]).performClick(nil)
        await controller.operationTask?.value

        let second = diffView.content.diff.lines.changes[1]
        #expect(lineOperator.calls == [FakeDiffLineOperator.Call(
            operation: .stage, basis: Self.basis(.workingTreeToIndex), selection: IndexEdit.Selection(changes: [second]), order: .paired
        )])
        #expect(prompter.confirmations.isEmpty)
    }

    /// 並列表示とインライン表示で同じ行を選べば同じ要求になる。追加と削除をまたいでよく、文脈の行は入らない
    @Test(arguments: DiffLayout.allCases)
    func selectedRowsBecomeTheSelection(layout: DiffLayout) async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff()
        diffView.layout = layout
        // 2 つ目の変更（17 行目の置き換えと 1 行の追加）の行と、その前の文脈の行
        let changeRows = diffView.rows.changeRows[1]
        let rows = IndexSet(integersIn: (changeRows.lowerBound - 1)..<changeRows.upperBound)
        diffView.tableView.selectRowIndexes(rows, byExtendingSelection: false)

        #expect(diffView.selectedLineSelection == IndexEdit.Selection(old: [16], new: [16, 17]))
        controller.stageSelectedChanges(nil)
        await controller.operationTask?.value
        #expect(lineOperator.calls.map(\.selection) == [IndexEdit.Selection(old: [16], new: [16, 17])])
    }

    /// 並列表示の 1 行だけを選ぶと、その行の左右だけになる
    @Test func sideBySideRowSelectsBothSidesOfThatRow() async throws {
        defer { tearDown() }
        let (_, _, diffView) = try await openDiff()
        let rows = diffView.rows.changeRows[1]
        diffView.tableView.selectRowIndexes(IndexSet(integer: rows.upperBound - 1), byExtendingSelection: false)
        #expect(diffView.selectedLineSelection == IndexEdit.Selection(old: [], new: [17]))
    }

    /// コンテキストメニューは、右クリックした行が選択の外ならその行に、ハンク見出しならそのハンクに働く
    @Test func contextMenuTargetsTheClickedRow() async throws {
        defer { tearDown() }
        let (_, _, diffView) = try await openDiff()
        let first = try #require(diffView.rows.changeRows.first?.first)
        diffView.tableView.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        let hunk = Self.hunkRows(of: diffView)[1]

        #expect(diffView.contextLineSelection(clickedRow: first) == IndexEdit.Selection(old: [1], new: [1]))
        #expect(diffView.contextLineSelection(clickedRow: hunk) == IndexEdit.Selection(changes: [diffView.content.diff.lines.changes[1]]))
        #expect(diffView.contextLineSelection(clickedRow: 0) == nil)

        let menu = try #require(diffView.tableView.menu)
        diffView.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == [SourceControlStrings.stage, SourceControlStrings.discard])
    }

    // MARK: - 破棄の確認

    /// 破棄は確認を経る。キャンセルしたら何もしない
    @Test func discardAsksBeforeApplying() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff()
        let row = Self.hunkRows(of: diffView)[0]
        let selection = try #require(diffView.selection(forHunkAt: row))

        prompter.answer = false
        controller.perform(.discard, selection: selection)
        await controller.operationTask?.value
        #expect(prompter.confirmations == [DiffLineOperationPresentation.discardConfirmation(fileName: "a.txt", hasUnsavedChanges: false)])
        #expect(lineOperator.calls.isEmpty)

        prompter.answer = true
        controller.perform(.discard, selection: selection)
        await controller.operationTask?.value
        #expect(lineOperator.calls.map(\.operation) == [.discard])
    }

    /// 設定で破棄の確認を切ると、確認を出さずに破棄する（SET-05、K7。T52）
    @Test func discardSkipsTheConfirmationWhenTurnedOff() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        fixture.settings.confirmsDiscardingChanges = false
        let selection = try #require(diffView.selection(forHunkAt: Self.hunkRows(of: diffView)[0]))

        controller.perform(.discard, selection: selection)
        await controller.operationTask?.value
        #expect(prompter.confirmations.isEmpty)
        #expect(lineOperator.calls.map(\.operation) == [.discard])
    }

    /// 行単位のステージの並びは、操作を始めるときの設定を渡す（SET-05、DF-15。T52）
    @Test(arguments: IndexEdit.LineOrder.allCases)
    func lineOperationsPassTheOrderSetting(order: IndexEdit.LineOrder) async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openDiff()
        fixture.settings.lineStagingOrder = order
        let selection = try #require(diffView.selection(forHunkAt: Self.hunkRows(of: diffView)[0]))

        controller.perform(.stage, selection: selection)
        await controller.operationTask?.value
        controller.perform(.discard, selection: selection)
        await controller.operationTask?.value
        #expect(lineOperator.calls.map(\.order) == [order, order])
    }

    /// ステージとアンステージは確認しない
    @Test func stagingDoesNotAsk() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff(comparison: .indexToHead)
        let selection = try #require(diffView.selection(forHunkAt: Self.hunkRows(of: diffView)[0]))
        controller.perform(.unstage, selection: selection)
        await controller.operationTask?.value
        #expect(prompter.confirmations.isEmpty)
        #expect(lineOperator.calls.map(\.operation) == [.unstage])
    }

    /// 未保存の変更があることを確認の説明で知らせる（K8）
    @Test func discardConfirmationMentionsUnsavedChanges() {
        let plain = DiffLineOperationPresentation.discardConfirmation(fileName: "a.txt", hasUnsavedChanges: false)
        let unsaved = DiffLineOperationPresentation.discardConfirmation(fileName: "a.txt", hasUnsavedChanges: true)
        #expect(plain.message.contains("a.txt"))
        #expect(unsaved.message == plain.message)
        #expect(unsaved.informativeText.hasPrefix(plain.informativeText))
        #expect(unsaved.informativeText.count > plain.informativeText.count)
    }

    /// 実行中は、ほかの操作を始めない（ボタンも押せない）
    @Test func oneOperationAtATime() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff()
        prompter.answer = false
        let selection = try #require(diffView.selection(forHunkAt: Self.hunkRows(of: diffView)[0]))
        controller.perform(.discard, selection: selection)
        #expect(!controller.canPerform(.stage))
        #expect(!diffView.lineOperationsEnabled)
        await controller.operationTask?.value
        #expect(controller.canPerform(.stage))
        #expect(diffView.lineOperationsEnabled)
    }

    // MARK: - 計算した後に変わっていたとき

    /// インデックスか作業ツリーが変わっていたら、差分を計算し直して知らせる
    @Test(arguments: [
        GitIndexError.indexChanged(RepoPath("a.txt")) as any Error & Sendable,
        RepositoryError.workingTreeChanged(RepoPath("a.txt")),
    ])
    func staleDiffIsRecomputed(error: any Error & Sendable) async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openDiff()
        let loads = loader.loads.count
        lineOperator.error = error
        controller.perform(.stage, selection: try #require(diffView.selection(forHunkAt: Self.hunkRows(of: diffView)[0])))
        await controller.operationTask?.value

        #expect(loader.loads.count == loads + 1)
        #expect(prompter.notices == [DiffLineOperationPresentation.staleDiffNotice])
    }

    /// 比較対象を切り替えたら、新しい差分が届くまで操作しない（前の比較対象の差分で操作しない）
    @Test func switchingComparisonStopsOperationsUntilLoaded() async throws {
        defer { tearDown() }
        let (fixture, controller, _) = try await openDiff()
        loader.results[.indexToHead] = nil
        fixture.documents.setComparison(.indexToHead, of: try #require(fixture.documents.selected))
        controller.applyModelChanges()
        for operation in DiffLineOperation.allCases {
            #expect(!controller.canPerform(operation))
        }

        let generation = try #require(fixture.documents.selected?.diff).beginLoading()
        try #require(fixture.documents.selected?.diff).deliver(try await Self.content(basis: Self.basis(.indexToHead)), generation: generation)
        controller.applyModelChanges()
        #expect(controller.canPerform(.unstage))
        #expect(!controller.canPerform(.stage))
    }

    // MARK: - 文言

    @Test func lineEditingUnsupportedHasAMessage() throws {
        let content = try #require(ErrorPresenter.content(for: GitIndexError.lineEditingUnsupported(RepoPath("dir/big.bin"), .filter("lfs"))))
        #expect(content.message.contains("big.bin"))
        #expect(content.informativeText.contains("lfs"))
        for limitation in [LineEditingLimitation.submodule, .symbolicLink, .conflict, .pathNotUTF8, .encodingChanged] {
            let other = try #require(ErrorPresenter.content(for: GitIndexError.lineEditingUnsupported(RepoPath("x"), limitation)))
            #expect(other.informativeText != content.informativeText)
        }
    }

    @Test func staleErrorsAreRecognized() {
        #expect(DiffLineOperationPresentation.isStaleDiffError(GitIndexError.indexChanged(RepoPath("a"))))
        #expect(DiffLineOperationPresentation.isStaleDiffError(RepositoryError.workingTreeChanged(RepoPath("a"))))
        #expect(!DiffLineOperationPresentation.isStaleDiffError(RepositoryError.notAvailable))
        #expect(!DiffLineOperationPresentation.isStaleDiffError(CancellationError()))
    }

    @Test func hunkButtonTitlesAreDistinct() {
        let titles = DiffLineOperation.allCases.map { DiffLineOperationPresentation.hunkButtonTitle($0) }
        #expect(Set(titles).count == titles.count)
    }
}
