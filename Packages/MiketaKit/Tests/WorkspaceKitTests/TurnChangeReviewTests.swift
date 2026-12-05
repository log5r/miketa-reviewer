import DiffCore
import Foundation
import GitKit
import Testing
@testable import WorkspaceKit

// ターンの差分での採否の読み替え（T73。設計 2.5 の「ターンの差分のタブ」の「採否」。RV-03、M4）

private let indexID = ObjectID(hex: String(repeating: "1", count: 40))!
private let headID = ObjectID(hex: String(repeating: "2", count: 40))!

private func tracked(_ path: String, unstaged: ChangeKind? = .modified) -> StatusEntry {
    .tracked(TrackedChange(
        path: RepoPath(path), staged: nil, unstaged: unstaged,
        headMode: .regular, indexMode: .regular, worktreeMode: unstaged == .deleted ? .none : .regular,
        headID: headID, indexID: indexID
    ))
}

private func data(_ string: String?) -> Data? { string.map { Data($0.utf8) } }

private func turn(_ old: String?, _ new: String?) -> TurnChangeComputer.Input {
    TurnChangeComputer.Input(
        old: data(old), new: data(new),
        oldMode: old == nil ? .none : .regular, newMode: new == nil ? .none : .regular
    )
}

private func workingTree(_ index: String?, _ file: String?, entry: StatusEntry?) -> DiffTabComputer.Input {
    DiffTabComputer.Input(old: data(index), new: data(file), entry: entry, comparison: .workingTreeToIndex)
}

private let before = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
private let after = "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nNINE\nten\n"

struct TurnChangeReviewTests {
    /// 作業ツリーが終了時と、インデックスが開始時と同じなら、作業ツリー対インデックスの前提にする
    @Test func untouchedFilesAreReadAsWorkingTreeToIndex() throws {
        let basis = try #require(TurnChangeReview.basis(
            turn: turn(before, after), workingTree: workingTree(before, after, entry: tracked("a.txt"))
        ))
        #expect(basis.path == RepoPath("a.txt"))
        #expect(basis.comparison == .workingTreeToIndex)
        #expect(basis.indexID == indexID)
        #expect(basis.operations == [.stage, .discard])
    }

    /// ターンの後に作業ツリーかインデックスが変わったら読み替えない
    @Test func changesAfterTheTurnDisableTheReview() {
        // 作業ツリーを手で直した
        #expect(TurnChangeReview.basis(
            turn: turn(before, after), workingTree: workingTree(before, after + "eleven\n", entry: tracked("a.txt"))
        ) == nil)
        // ハンクをステージした（インデックスが開始時と違う）
        let staged = "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
        #expect(TurnChangeReview.basis(
            turn: turn(before, after), workingTree: workingTree(staged, after, entry: tracked("a.txt"))
        ) == nil)
        // 状態の項目がない（変更のないファイル）
        #expect(TurnChangeReview.basis(turn: turn(before, after), workingTree: workingTree(before, after, entry: nil)) == nil)
    }

    /// 追加は未追跡のファイル、削除は作業ツリーにないファイルとして読み替える
    @Test func addedAndDeletedFilesAreReadAcross() throws {
        let added = try #require(TurnChangeReview.basis(
            turn: turn(nil, "new\n"), workingTree: workingTree(nil, "new\n", entry: .untracked(RepoPath("b.txt")))
        ))
        #expect(added.isUntracked)
        #expect(!added.oldExists)
        let deleted = try #require(TurnChangeReview.basis(
            turn: turn("old\n", nil), workingTree: workingTree("old\n", nil, entry: tracked("c.txt", unstaged: .deleted))
        ))
        #expect(!deleted.newExists)
        // 片側だけない（ターンの後にファイルを作り直した）なら読み替えない
        #expect(TurnChangeReview.basis(
            turn: turn(nil, "new\n"), workingTree: workingTree("", "new\n", entry: tracked("b.txt"))
        ) == nil)
    }

    /// 名前変更、サブモジュール、競合、作業ツリー対インデックス以外の比較は読み替えない
    @Test func unsupportedChangesAreNotReadAcross() {
        var renamed = turn(before, after)
        renamed.renamedFrom = RepoPath("old.txt")
        #expect(TurnChangeReview.basis(turn: renamed, workingTree: workingTree(before, after, entry: tracked("a.txt"))) == nil)
        var submodule = turn(nil, nil)
        submodule.oldMode = .submodule
        submodule.newMode = .submodule
        #expect(TurnChangeReview.basis(turn: submodule, workingTree: workingTree(nil, nil, entry: tracked("m"))) == nil)
        let conflict = StatusEntry.conflict(Conflict(path: RepoPath("a.txt"), kind: .bothModified, stageModes: [], worktreeMode: .regular, stageIDs: []))
        #expect(TurnChangeReview.basis(turn: turn(before, after), workingTree: workingTree(before, after, entry: conflict)) == nil)
        let headSide = DiffTabComputer.Input(old: data(before), new: data(after), entry: tracked("a.txt"), comparison: .workingTreeToHead)
        #expect(TurnChangeReview.basis(turn: turn(before, after), workingTree: headSide) == nil)
    }

    /// 読み替えた差分のハンクと行の番号は、ターンの差分と同じ（選択をそのまま使える）
    @Test func readAcrossLinesMatchTheTurnDiff() async throws {
        let turnContent = try await TurnChangeComputer.compute(turn(before, after))
        let workingTreeContent = try await DiffTabComputer.compute(workingTree(before, after, entry: tracked("a.txt")))
        guard case .text(let turnDiff) = turnContent.body, case .text(let workingTreeDiff) = workingTreeContent.body else {
            Issue.record("テキストの差分にならない")
            return
        }
        #expect(turnDiff.diff.lines.changes == workingTreeDiff.diff.lines.changes)
        #expect(turnDiff.diff.lines.changes.map(\.new) == [1..<2, 8..<9])
        #expect(turnDiff.diff.old.bytes == workingTreeDiff.diff.old.bytes)
        #expect(turnDiff.diff.new.bytes == workingTreeDiff.diff.new.bytes)
    }
}
