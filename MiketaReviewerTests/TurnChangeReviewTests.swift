import AgentKit
import AppKit
import DiffCore
import Foundation
import GitKit
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ターンの差分の採否（T73。設計書 2.5 の「ターンの差分のタブ」の「採否」。仕様 RV-03、DF-15。計画 3 の M4）
@MainActor
final class TurnChangeReviewTests {
    /// ターンの差分の読み取り口の代わり。採否の前提は `basis` を返す
    final class FakeReader: TurnChangeReading {
        var basis: DiffEditBasis?

        func readTurnChange(_ target: TurnChangeTarget) async throws -> TurnChangeComputer.Input {
            TurnChangeComputer.Input(old: Data(TurnChangeReviewTests.old.utf8), new: Data(TurnChangeReviewTests.new.utf8))
        }

        func turnChanges(
            from start: TurnSummaryRecord.SnapshotReference, to end: TurnSummaryRecord.SnapshotReference
        ) async throws -> [TurnSummaryRecord.ChangedFile] { [] }

        func existingSnapshots(_ refNames: Set<String>) async -> Set<String>? { refNames }

        func turnChangeLocation(for target: TurnChangeTarget) -> DiffTabLocation? {
            WorkspacePath(target.file.path).map(DiffTabLocation.workspace)
        }

        func reviewBasis(for target: TurnChangeTarget, turn: TurnChangeComputer.Input) async throws -> DiffEditBasis? {
            basis
        }
    }

    /// 20 行の中で 2 行目と 17 行目を変えた差分（ハンクは 2 つ）
    static let old = (1...20).map { "line \($0)\n" }.joined()
    static let new = old.replacingOccurrences(of: "line 2\n", with: "LINE 2\n").replacingOccurrences(of: "line 17\n", with: "LINE 17\n")

    static let basis = DiffEditBasis(
        path: RepoPath("a.txt"), comparison: .workingTreeToIndex, indexID: ObjectID(hex: String(repeating: "2", count: 40))!,
        oldExists: true, newExists: true, isUntracked: false
    )

    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []
    private let reader = FakeReader()
    private let lineOperator = FakeDiffLineOperator()
    private let prompter = FakeChangesPrompter()

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "TurnChangeReviewTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    /// ターンの差分のタブを開き、読み終えた差分ビューを返す
    private func openTurnChange(
        basis: DiffEditBasis?
    ) async throws -> (EditorTabsFixture, DiffTabViewController, DiffViewController) {
        let fixture = try EditorTabsFixture(files: ["a.txt": Data(Self.new.utf8)], in: temporaryDirectory)
        fixtures.append(fixture)
        reader.basis = basis
        fixture.documents.turnChangeReader = reader
        fixture.tabs.diffLineOperator = lineOperator
        fixture.tabs.diffPrompter = prompter
        let ref = TurnSummaryRecord.SnapshotReference(refName: "refs/miketa/wt/s1/000001-turn-start", commit: String(repeating: "a", count: 40))
        let file = TurnSummaryRecord.ChangedFile(kind: .modified, path: "a.txt")
        let target = TurnChangeTarget(scope: .turn("turn-1"), start: ref, end: ref, files: [file], file: file)
        let tab = fixture.documents.openTurnChange(target, location: .workspace(WorkspacePath("a.txt")!), presentation: .pinned)
        for _ in 0..<1_000 where tab.diff?.loadedContent == nil {
            await Task.yield()
        }
        fixture.tabs.applyModelChanges()
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let diffView = try #require(controller.visibleDiffViewController)
        diffView.tableView.layoutSubtreeIfNeeded()
        return (fixture, controller, diffView)
    }

    private static func hunkCells(of diffView: DiffViewController) throws -> [DiffHeaderCellView] {
        try diffView.rows.rows.indices
            .filter { if case .hunkHeader = diffView.rows.rows[$0] { true } else { false } }
            .map { row in try #require(diffView.tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? DiffHeaderCellView) }
    }

    /// 読み替えられれば、ハンク見出しに「ハンクを採用」「ハンクを差し戻す…」を出し、作業ツリー対インデックスの前提で行う
    @Test func acceptAndRevertUseTheReadAcrossBasis() async throws {
        defer { tearDown() }
        let (_, controller, diffView) = try await openTurnChange(basis: Self.basis)
        let cells = try Self.hunkCells(of: diffView)
        #expect(cells.count == 2)
        let accept = try #require(cells[1].operationButtons[.stage])
        let revert = try #require(cells[1].operationButtons[.discard])
        #expect(!accept.isHidden && accept.isEnabled)
        #expect(!revert.isHidden && revert.isEnabled)
        #expect(cells[1].operationButtons[.unstage]?.isHidden == true)
        #expect(accept.title == DiffLineOperationPresentation.hunkButtonTitle(.stage, style: .review))
        #expect(revert.title == DiffLineOperationPresentation.hunkButtonTitle(.discard, style: .review))
        #expect(accept.toolTip == DiffLineOperationPresentation.hunkButtonHelp(.stage, style: .review))
        #expect(controller.openUnstagedDiffButton.isHidden)
        #expect(controller.noteTexts.isEmpty)

        accept.performClick(nil)
        await controller.operationTask?.value
        let second = diffView.content.diff.lines.changes[1]
        #expect(lineOperator.calls == [FakeDiffLineOperator.Call(
            operation: .stage, basis: Self.basis, selection: IndexEdit.Selection(changes: [second]), order: .paired
        )])

        // 差し戻しは差し戻しの文言で確かめる
        revert.performClick(nil)
        await controller.operationTask?.value
        #expect(prompter.confirmations == [DiffLineOperationPresentation.revertConfirmation(fileName: "a.txt", hasUnsavedChanges: false)])
        #expect(lineOperator.calls.map(\.operation) == [.stage, .discard])
    }

    /// 読み替えられなければ、ボタンを無効にして出し、注記と「未ステージの差分を開く」で案内する
    @Test func changedFilesPointToTheUnstagedDiff() async throws {
        defer { tearDown() }
        let (fixture, controller, diffView) = try await openTurnChange(basis: nil)
        for cell in try Self.hunkCells(of: diffView) {
            let visible = cell.operationButtons.filter { !$0.value.isHidden }
            #expect(Set(visible.keys) == [.stage, .discard])
            #expect(visible.values.allSatisfy { !$0.isEnabled })
        }
        #expect(!controller.canPerform(.stage))
        #expect(controller.noteTexts == [DiffTabPresentation.text(of: .reviewUnavailable)])
        #expect(!controller.openUnstagedDiffButton.isHidden)

        controller.openUnstagedDiffButton.performClick(nil)
        let opened = try #require(fixture.documents.selected)
        #expect(opened.kind == .diff)
        #expect(opened.path == WorkspacePath("a.txt"))
        #expect(opened.diff?.comparison == .workingTreeToIndex)
        #expect(opened.isPreview)
    }

    /// 未ステージの差分のボタンは題を変えず、ヘルプタグに採否の意味を添える。採否の題はほかと重ならない
    @Test func reviewTitlesAndHelpTags() {
        let git = DiffLineOperation.allCases.map { DiffLineOperationPresentation.hunkButtonTitle($0) }
        let review = [DiffLineOperation.stage, .discard].map { DiffLineOperationPresentation.hunkButtonTitle($0, style: .review) }
        #expect(Set(git + review).count == git.count + review.count)
        #expect(DiffLineOperationPresentation.hunkButtonHelp(.stage) != DiffLineOperationPresentation.hunkButtonTitle(.stage))
        #expect(DiffLineOperationPresentation.hunkButtonHelp(.discard) != DiffLineOperationPresentation.hunkButtonHelp(.discard, style: .review))
        let revert = DiffLineOperationPresentation.revertConfirmation(fileName: "a.txt", hasUnsavedChanges: true)
        #expect(revert.message.contains("a.txt"))
        #expect(revert.informativeText.components(separatedBy: "\n\n").count == 2)
        #expect(revert != DiffLineOperationPresentation.discardConfirmation(fileName: "a.txt", hasUnsavedChanges: true))
    }
}
