import AgentKit
import DiffCore
import Foundation
import GitKit
import Testing
@testable import WorkspaceKit

// ターンの差分のタブ（T70。設計 2.5 の「ターンの差分のタブ」。AG-13、DF-19、WS-05、M12）

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private typealias ChangedFile = TurnSummaryRecord.ChangedFile
private typealias Ref = TurnSummaryRecord.SnapshotReference

private let start = Ref(refName: "refs/miketa/wt/s1/000001-turn-start", commit: String(repeating: "a", count: 40))
private let end = Ref(refName: "refs/miketa/wt/s1/000002-turn-end", commit: String(repeating: "b", count: 40))
private let files = [
    ChangedFile(kind: .modified, path: "a.txt"),
    ChangedFile(kind: .added, path: "b.txt"),
    ChangedFile(kind: .deleted, path: "c.txt"),
    ChangedFile(kind: .renamed, path: "d.txt", oldPath: "old-d.txt"),
]

private func target(_ index: Int, scope: TurnChangeTarget.Scope = .turn("turn-1")) -> TurnChangeTarget {
    TurnChangeTarget(scope: scope, start: start, end: end, files: files, file: files[index])
}

struct TurnChangeTargetTests {
    @Test func pathsFollowTheKindOfChange() {
        #expect(target(0).oldPath == RepoPath("a.txt"))
        #expect(target(0).hasNewSide)
        #expect(target(1).oldPath == nil)
        #expect(target(2).oldPath == RepoPath("c.txt"))
        #expect(!target(2).hasNewSide)
        #expect(target(3).oldPath == RepoPath("old-d.txt"))
        #expect(target(3).path == RepoPath("d.txt"))
    }

    /// 次・前のファイル（DF-06）は一覧の並びで、端では止まる
    @Test func adjacentFilesStopAtTheEnds() {
        #expect(target(0).adjacentFile(.next) == files[1])
        #expect(target(0).adjacentFile(.previous) == nil)
        #expect(target(3).adjacentFile(.next) == nil)
        #expect(target(3).adjacentFile(.previous) == files[2])
    }

    @Test func targetsComeFromTurnSummaries() {
        let summary = TurnSummaryRecord(
            turn: "turn-1", stopReason: .endTurn, start: start, end: end, comparison: .compared(files), headChanged: false, excluded: []
        )
        #expect(TurnChangeTarget.turn(summary, file: files[1]) == target(1))
        var unrecorded = summary
        unrecorded.start = nil
        #expect(TurnChangeTarget.turn(unrecorded, file: files[1]) == nil)

        // セッション全体は、開始時の記録がある最初の要約と、終了時の記録がある最後の要約
        let later = Ref(refName: "refs/miketa/wt/s1/000004-turn-end", commit: String(repeating: "c", count: 40))
        let second = TurnSummaryRecord(
            turn: "turn-2", stopReason: .endTurn, start: nil, end: later, comparison: .notRecorded, headChanged: false, excluded: []
        )
        let third = TurnSummaryRecord(
            turn: "turn-3", stopReason: .endTurn, start: nil, end: nil, comparison: .failed("x"), headChanged: false, excluded: []
        )
        let bounds = TurnChangeTarget.sessionBounds(of: [unrecorded, summary, second, third])
        #expect(bounds?.start == start)
        #expect(bounds?.end == later)
        #expect(TurnChangeTarget.sessionBounds(of: [third]) == nil)
    }

    @Test func computerAddsTheRenameNoteAndNoEditBasis() async throws {
        let content = try await TurnChangeComputer.compute(TurnChangeComputer.Input(
            old: Data("one\n".utf8), new: Data("two\n".utf8), renamedFrom: RepoPath("old.txt")
        ))
        guard case .text(let diff) = content.body else { Issue.record("\(content.body)"); return }
        #expect(diff.oldLines == ["one"])
        #expect(diff.newLines == ["two"])
        #expect(content.notes == [.renamed(from: RepoPath("old.txt"), similarity: nil)])
        #expect(content.editBasis == nil)

        let added = try await TurnChangeComputer.compute(TurnChangeComputer.Input(old: nil, new: Data("x\n".utf8)))
        guard case .text(let addedDiff) = added.body else { Issue.record("\(added.body)"); return }
        #expect(addedDiff.oldLines.isEmpty)
        let binary = try await TurnChangeComputer.compute(TurnChangeComputer.Input(old: Data([0, 1, 2]), new: nil))
        guard case .binary = binary.body else { Issue.record("\(binary.body)"); return }
    }

    /// モードだけの変化は注記にする（内容は同じ）。名前変更の似ている度合いも出す
    @Test func computerNotesModeChanges() async throws {
        let content = try await TurnChangeComputer.compute(TurnChangeComputer.Input(
            old: Data("run\n".utf8), new: Data("run\n".utf8), renamedFrom: RepoPath("old.sh"), similarity: 100,
            oldMode: .regular, newMode: .executable
        ))
        guard case .identical = content.body else { Issue.record("\(content.body)"); return }
        #expect(content.notes == [
            .renamed(from: RepoPath("old.sh"), similarity: 100),
            .modeChanged(old: .regular, new: .executable),
        ])
        // 追加と削除（片側のモードがない）は注記にしない
        let added = try await TurnChangeComputer.compute(TurnChangeComputer.Input(old: nil, new: Data("x\n".utf8), newMode: .executable))
        #expect(added.notes.isEmpty)
    }

    /// サブモジュールは、内容の代わりにポインタ（コミット）の変化を出す
    @Test func computerShowsSubmodulePointers() async throws {
        let old = try #require(ObjectID(hex: String(repeating: "a", count: 40)))
        let new = try #require(ObjectID(hex: String(repeating: "b", count: 40)))
        let updated = try await TurnChangeComputer.compute(TurnChangeComputer.Input(
            old: nil, new: nil, oldMode: .submodule, newMode: .submodule, oldID: old, newID: new
        ))
        guard case .submodule(old, new, false) = updated.body else { Issue.record("\(updated.body)"); return }
        #expect(updated.notes.isEmpty)

        // ファイルからサブモジュールへ変わったときは、旧側はファイルのオブジェクトなので出さない
        let replaced = try await TurnChangeComputer.compute(TurnChangeComputer.Input(
            old: Data("x\n".utf8), new: nil, oldMode: .regular, newMode: .submodule, oldID: old, newID: new
        ))
        guard case .submodule(nil, new, false) = replaced.body else { Issue.record("\(replaced.body)"); return }
        #expect(replaced.notes == [.modeChanged(old: .regular, new: .submodule)])
    }
}

/// ターンの差分のタブの開き方、計算、保存と保留つきの復元
@MainActor
final class TurnChangeTabTests {
    final class FakeReader: TurnChangeReading {
        var contents: [String: (Data?, Data?)] = [:]
        var reads: [String] = []
        var existing: Set<String>? = []

        func readTurnChange(_ target: TurnChangeTarget) async throws -> TurnChangeComputer.Input {
            reads.append(target.file.path)
            let (old, new) = contents[target.file.path] ?? (nil, nil)
            return TurnChangeComputer.Input(old: old, new: new)
        }

        func turnChanges(
            from start: TurnSummaryRecord.SnapshotReference, to end: TurnSummaryRecord.SnapshotReference
        ) async throws -> [TurnSummaryRecord.ChangedFile] { files }

        func existingSnapshots(_ refNames: Set<String>) async -> Set<String>? {
            existing.map { $0.intersection(refNames) }
        }

        /// 指す先が分かるか（リポジトリを読み終えたか）
        var knowsLocations = true

        func turnChangeLocation(for target: TurnChangeTarget) -> DiffTabLocation? {
            knowsLocations ? WorkspacePath(target.file.path).map(DiffTabLocation.workspace) : nil
        }

        /// 採否の前提（T73）。返すものと尋ねられた回数
        var basis: DiffEditBasis?
        var basisError: (any Error)?
        var basisReads = 0

        func reviewBasis(for target: TurnChangeTarget, turn: TurnChangeComputer.Input) async throws -> DiffEditBasis? {
            basisReads += 1
            if let basisError { throw basisError }
            return basis
        }
    }

    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()
    let reader = FakeReader()

    private func makeDocuments() -> OpenDocuments {
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        documents.turnChangeReader = reader
        return documents
    }

    private func waitForLoad(_ document: OpenDocument) async {
        for _ in 0..<1_000 where document.diff?.loadedContent == nil {
            await Task.yield()
        }
    }

    @Test func openingLoadsOnceAndReusesTheTab() async {
        reader.contents["a.txt"] = (Data("one\n".utf8), Data("two\n".utf8))
        let documents = makeDocuments()
        let tab = documents.openTurnChange(target(0), location: .workspace(path("a.txt")), presentation: .preview)
        #expect(tab.kind == .turnChange)
        #expect(tab.isPreview)
        #expect(tab.turnChange == target(0))
        await waitForLoad(tab)
        guard case .text(let diff)? = tab.diff?.loadedContent?.body else { Issue.record("読めない"); return }
        #expect(diff.newLines == ["two"])

        // 同じものは同じタブ。固定で開き直すと固定にする。読み終えていれば計算し直さない
        let editor = documents.openTurnChange(target(1), location: .workspace(path("b.txt")), presentation: .pinned)
        let again = documents.openTurnChange(target(0), location: .workspace(path("a.txt")), presentation: .pinned)
        #expect(again === tab)
        #expect(!tab.isPreview)
        await waitForLoad(editor)
        #expect(reader.reads == ["a.txt", "b.txt"])
        // 範囲が違えば別のタブ
        let session = documents.openTurnChange(target(0, scope: .session), location: .workspace(path("a.txt")), presentation: .pinned)
        #expect(session !== tab)
        // ファイルのパスで探す処理（エディタのタブ）とは結び付かない
        #expect(documents.document(at: path("a.txt")) == nil)
    }

    /// 採否の前提（T73）を中身に付ける。読み替えられず、テキストの変更があれば注記を足す
    @Test func reviewBasisIsAttachedOrNoted() async {
        reader.contents["a.txt"] = (Data("one\n".utf8), Data("two\n".utf8))
        reader.contents["b.txt"] = (Data("same\n".utf8), Data("same\n".utf8))
        let basis = DiffEditBasis(
            path: RepoPath("a.txt"), comparison: .workingTreeToIndex, indexID: nil, oldExists: true, newExists: true, isUntracked: false
        )
        reader.basis = basis
        let documents = makeDocuments()
        let tab = documents.openTurnChange(target(0), location: .workspace(path("a.txt")), presentation: .preview)
        await waitForLoad(tab)
        #expect(tab.diff?.loadedContent?.editBasis == basis)
        #expect(tab.diff?.loadedContent?.notes == [])

        reader.basis = nil
        let other = documents.openTurnChange(target(0, scope: .session), location: .workspace(path("a.txt")), presentation: .preview)
        await waitForLoad(other)
        #expect(other.diff?.loadedContent?.editBasis == nil)
        #expect(other.diff?.loadedContent?.notes == [.reviewUnavailable])

        // 今のファイルを読めなくても、スナップショットの差分は出し、採否だけを無効にする
        reader.basisError = WorkspaceError.fileTooLarge(path("a.txt"), size: 1 << 30)
        let unreadable = documents.openTurnChange(target(0, scope: .turn("turn-2")), location: .workspace(path("a.txt")), presentation: .preview)
        await waitForLoad(unreadable)
        guard case .text(let shown)? = unreadable.diff?.loadedContent?.body else { Issue.record("差分が出ない"); return }
        #expect(shown.newLines == ["two"])
        #expect(unreadable.diff?.loadedContent?.editBasis == nil)
        #expect(unreadable.diff?.loadedContent?.notes == [.reviewUnavailable])
        reader.basisError = nil

        // 変更がなければ案内しない
        let same = documents.openTurnChange(target(1), location: .workspace(path("b.txt")), presentation: .preview)
        await waitForLoad(same)
        #expect(same.diff?.loadedContent?.notes == [])
    }

    /// リポジトリの状態を読み直したら、選択中のターンの差分は計算し直し、ほかは選ばれたときに計算する（T73）
    @Test func invalidatingRecomputesTurnTabs() async {
        reader.contents["a.txt"] = (Data("one\n".utf8), Data("two\n".utf8))
        reader.contents["b.txt"] = (nil, Data("new\n".utf8))
        let documents = makeDocuments()
        let first = documents.openTurnChange(target(0), location: .workspace(path("a.txt")), presentation: .pinned)
        await waitForLoad(first)
        let second = documents.openTurnChange(target(1), location: .workspace(path("b.txt")), presentation: .pinned)
        await waitForLoad(second)
        #expect(reader.basisReads == 2)

        documents.invalidateDiffs()
        #expect(first.diff?.isNotLoaded == true)
        for _ in 0..<1_000 where reader.basisReads < 3 {
            await Task.yield()
        }
        #expect(reader.basisReads == 3)
        #expect(second.diff?.loadedContent != nil)

        documents.select(first)
        await waitForLoad(first)
        #expect(reader.basisReads == 4)
    }

    /// 指す先は読み取り口に尋ねる。分からなければ開かない
    @Test func openingAsksTheReaderForTheLocation() {
        let documents = makeDocuments()
        let tab = documents.openTurnChange(target(1), presentation: .preview)
        #expect(tab?.path == path("b.txt"))
        #expect(documents.selected === tab)
        reader.knowsLocations = false
        #expect(documents.openTurnChange(target(2), presentation: .preview) == nil)
        #expect(documents.documents.count == 1)
    }

    @Test func outsideFilesUseTheRepositoryPath() {
        let documents = makeDocuments()
        let tab = documents.openTurnChange(target(0), location: .outsideWorkspace(RepoPath("../a.txt")), presentation: .preview)
        #expect(tab.outsideWorkspacePath == RepoPath("../a.txt"))
        #expect(tab.path.isRoot)
        #expect(documents.state.turnChanges.first?.location == .outsideWorkspace(RepoPath("../a.txt")))
    }

    /// 保存し、復元では保留して、参照があるものだけを保存した位置に戻す（M12）
    @Test func restoredTurnTabsWaitForTheirSnapshots() async throws {
        let first = makeDocuments()
        _ = first.open(path("x.txt"), presentation: .pinned)
        first.openTurnChange(target(0), location: .workspace(path("a.txt")), presentation: .pinned)
        _ = first.open(path("y.txt"), presentation: .pinned)
        let gone = TurnChangeTarget(
            scope: .turn("turn-0"), start: Ref(refName: "refs/miketa/wt/s1/000000-turn-start", commit: start.commit), end: end,
            files: files, file: files[1]
        )
        first.openTurnChange(gone, location: .workspace(path("b.txt")), presentation: .pinned)
        let selectedTab = first.openTurnChange(target(2), location: .workspace(path("c.txt")), presentation: .pinned)
        #expect(first.selected === selectedTab)
        contents.setFile("x.txt", "x")
        contents.setFile("y.txt", "y")

        let state = try JSONDecoder().decode(OpenDocumentsState.self, from: JSONEncoder().encode(first.state))
        #expect(state.turnChanges.map(\.index) == [1, 3, 4])
        #expect(state.turnChanges.map(\.isSelected) == [false, false, true])
        #expect(state.tabs.map(\.path) == [path("x.txt"), path("y.txt")])

        let second = makeDocuments()
        await second.restore(state)
        #expect(second.documents.map(\.path) == [path("x.txt"), path("y.txt")])
        // 保留している間も、保存する状態に含める
        #expect(second.state.turnChanges == state.turnChanges)

        reader.existing = [start.refName, end.refName]
        await second.restorePendingTurnChanges()
        #expect(second.documents.map(\.path) == [path("x.txt"), path("a.txt"), path("y.txt"), path("c.txt")])
        #expect(second.documents.map(\.kind) == [.file, .turnChange, .file, .turnChange])
        #expect(second.selected?.turnChange == target(2))
        #expect(second.state.turnChanges.count == 2)
        // 2 度目は何もしない
        await second.restorePendingTurnChanges()
        #expect(second.documents.count == 4)
    }

    /// 参照を確かめられなければ戻さない（Git リポジトリでない、制限モード）
    @Test func uncheckableTurnTabsAreDropped() async {
        let first = makeDocuments()
        first.openTurnChange(target(0), location: .workspace(path("a.txt")), presentation: .pinned)
        let state = first.state
        reader.existing = nil
        let second = makeDocuments()
        await second.restore(state)
        await second.restorePendingTurnChanges()
        #expect(second.documents.isEmpty)
        #expect(second.state.turnChanges.isEmpty)
    }

    @Test func unreadableTurnTabStatesAreDropped() throws {
        let json = #"{"tabs":[],"turnChanges":[{"index":0,"isPreview":false},{"index":1,"target":{"bad":1},"path":"a.txt"}]}"#
        let state = try JSONDecoder().decode(OpenDocumentsState.self, from: Data(json.utf8))
        #expect(state.turnChanges.isEmpty)
        // ターンの差分のタブがなければ書かない（前の版と同じ形）
        let encoded = try JSONEncoder().encode(OpenDocumentsState())
        #expect(!String(decoding: encoded, as: UTF8.self).contains("turnChanges"))
    }
}
