import DiffCore
import Foundation
import GitKit
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

private let headID = ObjectID(hex: String(repeating: "1", count: 40))!
private let indexID = ObjectID(hex: String(repeating: "2", count: 40))!

/// 追跡中のファイルの状態の項目
private func tracked(
    _ path: String,
    originalPath: String? = nil,
    similarity: Int? = nil,
    staged: ChangeKind? = nil,
    unstaged: ChangeKind? = .modified,
    submodule: SubmoduleState? = nil,
    modes: (head: FileMode, index: FileMode, worktree: FileMode) = (.regular, .regular, .regular)
) -> StatusEntry {
    .tracked(TrackedChange(
        path: RepoPath(path), originalPath: originalPath.map(RepoPath.init), similarity: similarity,
        staged: staged, unstaged: unstaged, submodule: submodule,
        headMode: modes.head, indexMode: modes.index, worktreeMode: modes.worktree, headID: headID, indexID: indexID
    ))
}

// MARK: - 内容の振り分け（DF-17）

/// 差分の両側から、差分のタブの中身を作る（T43。設計 2.5 の「差分のタブ」。仕様 DF-17）
struct DiffTabComputerTests {
    private func compute(
        old: String?, new: String?, entry: StatusEntry? = nil, comparison: DiffComparison = .workingTreeToIndex,
        allowsLargeFile: Bool = false, options: LineDiffOptions = .init()
    ) async throws -> DiffTabContent {
        try await compute(oldBytes: old.map { Data($0.utf8) }, newBytes: new.map { Data($0.utf8) }, entry: entry, comparison: comparison,
                          allowsLargeFile: allowsLargeFile, options: options)
    }

    private func compute(
        oldBytes old: Data?, newBytes new: Data?, entry: StatusEntry? = nil, comparison: DiffComparison = .workingTreeToIndex,
        allowsLargeFile: Bool = false, options: LineDiffOptions = .init()
    ) async throws -> DiffTabContent {
        try await DiffTabComputer.compute(
            .init(old: old, new: new, entry: entry, comparison: comparison, allowsLargeFile: allowsLargeFile), options: options
        )
    }

    private func text(_ content: DiffTabContent) throws -> TextDiff {
        guard case .text(let diff) = content.body else {
            Issue.record("テキストの差分でない: \(content.body)")
            throw CancellationError()
        }
        return diff
    }

    @Test func textDiffSplitsLinesForDisplay() async throws {
        let content = try await compute(old: "a\nb\nc\n", new: "a\nB\nc\n")
        let diff = try text(content)
        #expect(diff.oldLines == ["a", "b", "c"])
        #expect(diff.newLines == ["a", "B", "c"])
        #expect(diff.diff.lines.changes == [LineChange(old: 1..<2, new: 1..<2)])
        #expect(content.notes.isEmpty)
    }

    @Test func sameContentsAreIdentical() async throws {
        if case .identical = try await compute(old: "a\n", new: "a\n").body {} else { Issue.record("同じ内容が変更なしにならない") }
        if case .identical = try await compute(old: nil, new: nil).body {} else { Issue.record("両側がないのに変更なしにならない") }
    }

    /// 新規（旧側がない）は全行が追加、削除（新側がない）は全行が削除
    @Test func missingSideIsEmpty() async throws {
        let added = try text(try await compute(old: nil, new: "a\nb\n"))
        #expect(added.oldLines.isEmpty)
        #expect(added.diff.lines.changes == [LineChange(old: 0..<0, new: 0..<2)])

        let removed = try text(try await compute(old: "a\n", new: nil))
        #expect(removed.newLines.isEmpty)
        #expect(removed.diff.lines.changes == [LineChange(old: 0..<1, new: 0..<0)])
    }

    @Test func binaryContentsHaveNoTextDiff() async throws {
        let binary = Data([0x00, 0x01, 0x02, 0x00, 0xFF])
        let content = try await compute(oldBytes: Data("a\n".utf8), newBytes: binary)
        guard case .binary(let oldSize, let newSize) = content.body else {
            Issue.record("バイナリにならない: \(content.body)")
            return
        }
        #expect(oldSize == 2)
        #expect(newSize == 5)
    }

    /// 閾値を超えたら計算せず、「差分を表示」の後は計算する（K10）
    @Test func largeFilesWaitForRequest() async throws {
        let line = String(repeating: "x", count: 1_000) + "\n"
        let old = String(repeating: line, count: 3_000)
        let new = old + String(repeating: line, count: 2_000)
        if case .tooLarge(let oldSize, let newSize) = try await compute(old: old, new: new).body {
            #expect(oldSize == old.utf8.count)
            #expect(newSize == new.utf8.count)
        } else {
            Issue.record("大きさの閾値で止まらない")
        }
        let allowed = try text(try await compute(old: old, new: new, allowsLargeFile: true))
        #expect(allowed.newLines.count == 5_000)
    }

    @Test func manyLinesWaitForRequest() async throws {
        let old = String(repeating: "a\n", count: DiffTabComputer.maximumLineCount + 1)
        if case .tooLarge = try await compute(old: old, new: old + "b\n").body {} else { Issue.record("行の数の閾値で止まらない") }
    }

    @Test func encodingAndLineEndingDifferencesAreNoted() async throws {
        let bom = try await compute(oldBytes: Data("a\n".utf8), newBytes: Data([0xEF, 0xBB, 0xBF] + Array("a\nb\n".utf8)))
        #expect(bom.notes == [.encodingDiffers(old: .utf8, new: TextFormat(encoding: .utf8, hasByteOrderMark: true))])
        // BOM は 1 行目に含まれるが、表示用の行には出さない
        #expect(try text(bom).newLines == ["a", "b"])

        let endings = try await compute(old: "a\nb\n", new: "a\r\nb\r\nc\r\n")
        #expect(endings.notes == [.lineEndingDiffers(old: .lf, new: .crlf)])
        #expect(try text(endings).newLines == ["a", "b", "c"])
    }

    @Test func lfsPointersAreNoted() async throws {
        let oid = String(repeating: "a", count: 64)
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(oid)\nsize 12345\n"
        let content = try await compute(old: nil, new: pointer)
        #expect(content.notes == [.lfsPointer])
        #expect(try text(content).newLines.count == 3)
    }

    /// 作業ツリーの実体から作るポインタは、LFS の仕様の形で、内容の SHA-256 と大きさを持つ
    @Test func lfsPointerOfPayload() throws {
        let pointer = DiffTabComputer.lfsPointer(of: Data("hello\n".utf8))
        let parsed = try #require(GitParser.lfsPointer(pointer))
        #expect(parsed.oid == "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03")
        #expect(parsed.size == 6)
        #expect(String(decoding: pointer, as: UTF8.self).hasPrefix("version https://git-lfs.github.com/spec/v1\noid sha256:"))
    }

    @Test func timedOutDiffIsApproximate() async throws {
        let old = (0..<200).map { "line \($0)\n" }.joined()
        let new = (0..<200).map { "line \($0 * 7 % 200)\n" }.joined()
        let content = try await compute(old: old, new: new, options: LineDiffOptions(timeLimit: .zero))
        #expect(content.notes == [.approximate])
    }

    /// 名前変更は、インデックス対 HEAD と作業ツリー対 HEAD で注記する（作業ツリー対インデックスの側には名前変更がない）
    @Test func renameIsNotedOnTheStagedSide() async throws {
        let entry = tracked("new.txt", originalPath: "old.txt", similarity: 90, staged: .renamed, unstaged: nil)
        for comparison in [DiffComparison.indexToHead, .workingTreeToHead] {
            let content = try await compute(old: "a\n", new: "a\nb\n", entry: entry, comparison: comparison)
            #expect(content.notes == [.renamed(from: RepoPath("old.txt"), similarity: 90)], "\(comparison)")
        }
        #expect(try await compute(old: "a\n", new: "a\nb\n", entry: entry, comparison: .workingTreeToIndex).notes.isEmpty)
    }

    /// モードの変化は、比べる 2 つの側のモードで決める
    @Test func modeChangeComparesTheTwoSides() async throws {
        let entry = tracked("run.sh", modes: (.regular, .regular, .executable))
        let content = try await compute(old: "echo\n", new: "echo\n", entry: entry, comparison: .workingTreeToIndex)
        #expect(content.notes == [.modeChanged(old: .regular, new: .executable)])
        if case .identical = content.body {} else { Issue.record("内容が同じなのに変更なしにならない") }
        #expect(try await compute(old: "echo\n", new: "echo\n", entry: entry, comparison: .indexToHead).notes.isEmpty)
    }

    @Test func submodulePointer() async throws {
        let state = SubmoduleState(commitChanged: true, hasTrackedChanges: false, hasUntrackedChanges: false)
        let entry = tracked("lib", staged: .modified, unstaged: .modified, submodule: state, modes: (.submodule, .submodule, .submodule))

        guard case .submodule(let old, let new, let changed) = try await compute(old: nil, new: nil, entry: entry, comparison: .indexToHead).body else {
            Issue.record("サブモジュールにならない")
            return
        }
        #expect(old == headID)
        #expect(new == indexID)
        #expect(!changed)

        guard case .submodule(let old, let new, let changed) = try await compute(old: nil, new: nil, entry: entry, comparison: .workingTreeToIndex).body else {
            Issue.record("サブモジュールにならない")
            return
        }
        #expect(old == indexID)
        #expect(new == nil)
        #expect(changed)
    }

    /// 内容がない側は、もう片側の改行の単位にそろえる（T46。新規の UTF-16 のファイルの一部をステージしても止まらない）
    @Test func emptySideTakesTheOtherSidesLineBreakUnit() async throws {
        let utf16: [UInt8] = [0xFF, 0xFE] + Array("x\ny\n".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let added = try await compute(oldBytes: nil, newBytes: Data(utf16), entry: .untracked(RepoPath("new.txt")))
        guard case .text(let addedDiff) = added.body else {
            Issue.record("テキストの差分にならない: \(added.body)")
            return
        }
        #expect(addedDiff.diff.old.unit == .utf16LittleEndian)
        #expect(addedDiff.diff.new.unit == .utf16LittleEndian)
        let firstLine = IndexEdit.stage(addedDiff.diff, selection: IndexEdit.Selection(new: [0]))
        #expect(firstLine.bytes == Array(utf16.prefix(6)))

        // 中身を消した（空のファイルが残る）側も同じ
        let emptied = try await compute(oldBytes: Data(utf16), newBytes: Data(), entry: tracked("a.txt"))
        guard case .text(let emptiedDiff) = emptied.body else {
            Issue.record("テキストの差分にならない: \(emptied.body)")
            return
        }
        #expect(emptiedDiff.diff.new.unit == .utf16LittleEndian)
    }

    /// 選んだ変更の操作の前提（T46）。テキストの差分で、追跡中か未追跡の項目があるときだけ作る
    @Test func editBasisRecordsWhatTheDiffWasComputedFrom() async throws {
        let modified = try await compute(old: "a\n", new: "b\n", entry: tracked("a.txt"), comparison: .workingTreeToIndex)
        #expect(modified.editBasis == DiffEditBasis(
            path: RepoPath("a.txt"), comparison: .workingTreeToIndex, indexID: indexID, oldExists: true, newExists: true, isUntracked: false
        ))
        #expect(modified.editBasis?.operations == [.stage, .discard])

        let untracked = try await compute(old: nil, new: "new\n", entry: .untracked(RepoPath("new.txt")))
        #expect(untracked.editBasis == DiffEditBasis(
            path: RepoPath("new.txt"), comparison: .workingTreeToIndex, indexID: nil, oldExists: false, newExists: true, isUntracked: true
        ))

        // ステージ済みの削除（インデックスに項目がない。oid は 0）
        let deletedEntry = StatusEntry.tracked(TrackedChange(
            path: RepoPath("gone.txt"), staged: .deleted, unstaged: nil,
            headMode: .regular, indexMode: .none, worktreeMode: .none, headID: headID, indexID: ObjectID(hex: String(repeating: "0", count: 40))!
        ))
        let deleted = try await compute(old: "a\n", new: nil, entry: deletedEntry, comparison: .indexToHead)
        #expect(deleted.editBasis?.indexID == nil)
        #expect(deleted.editBasis?.newExists == false)
        #expect(deleted.editBasis?.operations == [.unstage])

        // 項目がない（状態を読んだ後に変わった）、競合、テキストでない差分には作らない
        #expect(try await compute(old: "a\n", new: "b\n", entry: nil).editBasis == nil)
        let conflict = StatusEntry.conflict(Conflict(
            path: RepoPath("c.txt"), kind: .bothModified,
            stageModes: [.regular, .regular, .regular], worktreeMode: .regular, stageIDs: [headID, headID, indexID]
        ))
        #expect(try await compute(old: "a\n", new: "b\n", entry: conflict, comparison: .workingTreeToHead).editBasis == nil)
        #expect(try await compute(oldBytes: Data([0, 1]), newBytes: Data([0, 2]), entry: tracked("bin")).editBasis == nil)
    }

    /// 比較対象ごとに使える操作（T46）
    @Test func operationsDependOnTheComparison() {
        #expect(DiffLineOperation.available(in: .workingTreeToIndex) == [.stage, .discard])
        #expect(DiffLineOperation.available(in: .indexToHead) == [.unstage])
        #expect(DiffLineOperation.available(in: .workingTreeToHead).isEmpty)
    }

    /// 「変更」ナビゲータから開くときの既定（K5）
    @Test func defaultComparisonForGroups() {
        #expect(DiffComparison.default(for: .unstaged) == .workingTreeToIndex)
        #expect(DiffComparison.default(for: .untracked) == .workingTreeToIndex)
        #expect(DiffComparison.default(for: .staged) == .indexToHead)
        #expect(DiffComparison.default(for: .conflicted) == .workingTreeToHead)
    }
}

// MARK: - タブの一覧（K4、L7）

/// 差分のタブの開き方と保存（T43。設計 2.5 の「差分のタブ」。仕様 ED-10、WS-05）
@MainActor
struct DiffTabListTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    /// 計算を記録するだけの受け手
    private final class RecordingLoader: DiffLoading {
        var loads: [WorkspacePath] = []
        var cancels: [WorkspacePath] = []

        func loadDiff(of document: OpenDocument) {
            loads.append(document.path)
        }

        func cancelDiff(of document: OpenDocument) {
            cancels.append(document.path)
        }
    }

    private func makeDocuments(_ loader: RecordingLoader) -> OpenDocuments {
        contents.setFile("a.txt", "a\n")
        contents.setFile("b.txt", "b\n")
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        documents.diffLoader = loader
        return documents
    }

    /// 差分のタブはエディタのタブとは別に開く。`document(at:)` はエディタのタブだけを返す
    @Test func diffTabIsSeparateFromTheEditorTab() {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let editor = documents.open(path("a.txt"), presentation: .pinned)

        let diff = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .pinned)

        #expect(diff !== editor)
        #expect(diff.kind == .diff)
        #expect(diff.diff?.comparison == .workingTreeToIndex)
        #expect(documents.documents.count == 2)
        #expect(documents.document(at: path("a.txt")) === editor)
        #expect(documents.diffDocument(at: path("a.txt")) === diff)
        #expect(documents.selected === diff)
        #expect(loader.loads == [path("a.txt")])
        // 差分のタブは読まない（エディタの内容を持たない）
        if case .notLoaded = diff.content {} else { Issue.record("差分のタブを読んだ: \(diff.content)") }
    }

    /// プレビュータブはエディタと差分で 1 つを共有する（K4）
    @Test func previewIsShared() {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let editor = documents.open(path("a.txt"), presentation: .preview)

        let diff = documents.openDiff(path("b.txt"), comparison: .indexToHead, presentation: .preview)
        #expect(documents.documents.count == 1 && documents.documents.first === diff)
        #expect(editor.isClosed)
        #expect(documents.preview === diff)

        let again = documents.open(path("b.txt"), presentation: .preview)
        #expect(documents.documents.count == 1 && documents.documents.first === again)
        #expect(diff.isClosed)
        #expect(loader.cancels == [path("b.txt")])
    }

    /// 開いている差分のタブを別の比較対象で開くと、同じタブで比較対象が変わる。固定の要求なら固定になる
    @Test func reopeningChangesTheComparison() throws {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let diff = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .preview)

        let same = documents.openDiff(path("a.txt"), comparison: .indexToHead, presentation: .pinned)

        #expect(same === diff)
        #expect(!diff.isPreview)
        #expect(diff.diff?.comparison == .indexToHead)
        #expect(loader.loads.count == 2)
    }

    /// タブの中で比較対象を変えると計算し直す。選ばれていないタブは選ばれたときに計算する
    @Test func switchingComparisonRecomputes() throws {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let diff = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .pinned)
        let editor = documents.open(path("b.txt"), presentation: .pinned)
        loader.loads = []

        documents.setComparison(.workingTreeToHead, of: diff)
        #expect(diff.diff?.comparison == .workingTreeToHead)
        #expect(loader.loads.isEmpty)

        documents.select(diff)
        #expect(loader.loads == [path("a.txt")])
        documents.select(editor)
    }

    /// 変化の後は、選択中の差分だけをすぐに計算し直し、ほかは選ばれたときに計算する
    @Test func invalidationRecomputesOnlyTheSelectedDiff() {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let first = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .pinned)
        let second = documents.openDiff(path("b.txt"), comparison: .workingTreeToIndex, presentation: .pinned)
        loader.loads = []

        documents.invalidateDiffs()
        #expect(loader.loads == [path("b.txt")])

        documents.select(first)
        #expect(loader.loads == [path("b.txt"), path("a.txt")])
        #expect(documents.selected === first)
        _ = second
    }

    /// 保存と復元。同じパスのエディタと差分のタブは別に残り、差分のタブはファイルがなくても戻る
    @Test func stateRoundTripsDiffTabs() async throws {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        documents.open(path("a.txt"), presentation: .pinned)
        documents.openDiff(path("deleted.txt"), comparison: .indexToHead, presentation: .pinned)
        documents.openDiff(path("a.txt"), comparison: .workingTreeToHead, presentation: .preview)

        let data = try JSONEncoder().encode(documents.state)
        let state = try JSONDecoder().decode(OpenDocumentsState.self, from: data)
        #expect(state == documents.state)
        #expect(state.selectedPath == path("a.txt"))
        #expect(state.selectedIsDiff)

        let restored = OpenDocuments(content: contents, makeTextDocument: factory.make)
        let restoredLoader = RecordingLoader()
        restored.diffLoader = restoredLoader
        await restored.restore(state)

        #expect(restored.documents.map(\.path.description) == ["a.txt", "deleted.txt", "a.txt"])
        #expect(restored.documents.map(\.kind) == [.file, .diff, .diff])
        #expect(restored.documents.map { $0.diff?.comparison } == [nil, .indexToHead, .workingTreeToHead])
        #expect(restored.selected === restored.diffDocument(at: path("a.txt")))
        #expect(restored.selected?.isPreview == true)
        #expect(restoredLoader.loads == [path("a.txt")])
    }

    /// 比較対象が読めない差分のタブは捨てる。古い形式（比較対象の鍵がない）はエディタのタブ
    @Test func unreadableComparisonDropsTheTab() throws {
        let json = """
        {"tabs": [{"path": "a.txt", "diff": "unknown"}, {"path": "b.txt"}, {"path": "c.txt", "diff": "indexToHead"}],
         "selectedPath": "c.txt", "selectedIsDiff": true}
        """
        let state = try JSONDecoder().decode(OpenDocumentsState.self, from: Data(json.utf8))
        #expect(state.tabs == [
            OpenDocumentTabState(path: path("b.txt")),
            OpenDocumentTabState(path: path("c.txt"), diff: .indexToHead),
        ])
        #expect(state.selectedPath == path("c.txt"))
        #expect(state.selectedIsDiff)
    }

    /// 選んだ種類のタブがなければ、選択はない
    @Test func selectionMustMatchTheKind() {
        let state = OpenDocumentsState(tabs: [OpenDocumentTabState(path: path("a.txt"))], selectedPath: path("a.txt"), selectedIsDiff: true)
        #expect(state.selectedPath == nil)
        #expect(!state.selectedIsDiff)
    }

    /// 名前変更・移動では差分のタブも付け替え、計算し直す。削除の確認などで数える文書には入れない
    @Test func relocationMovesDiffTabs() {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let diff = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .pinned)
        loader.loads = []

        documents.relocate(for: PathMove(source: path("a.txt"), destination: path("c.txt")))

        #expect(diff.path == path("c.txt"))
        #expect(loader.loads == [path("c.txt")])
        #expect(documents.documents(affectedBy: [path("c.txt")]).isEmpty)
    }
}

// MARK: - セッションでの計算

/// 差分のタブの計算（T43。設計 2.5 の「差分のタブ」。仕様 DF-13）
@MainActor
struct DiffTabSessionTests {
    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
    private let files = FakeFileContents()
    private let host: FakeWorkspaceHost
    private let clock = ManualClock()
    private var client: FakeGitClient { host.git.client }

    init() {
        host = FakeWorkspaceHost(fileContents: files)
    }

    private func status(_ entries: [StatusEntry]) -> RepositoryStatus {
        RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil), entries: entries)
    }

    private func startTrustedSession() async throws -> WorkspaceSession {
        host.git.setOutcome(.repository(FakeGit.location(workTree: root.path(percentEncoded: false))))
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        try await session.decideTrust(.trusted)
        await waitUntil { if case .loaded = session.repository.state { true } else { false } }
        return session
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    private func newLines(_ document: OpenDocument) -> [String]? {
        guard case .text(let diff) = document.diff?.loadedContent?.body else { return nil }
        return diff.newLines
    }

    /// 作業ツリー対インデックスは、インデックスを作業ツリーの形で読み、ディスクと比べる
    @Test func workingTreeAgainstIndex() async throws {
        client.setStatus(status([tracked("a.txt")]))
        client.setBlob(.index, "a.txt", "a\nb\n")
        files.setFile("a.txt", "a\nB\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .preview)
        await session.waitForPendingDiffs()

        guard case .text(let diff) = document.diff?.loadedContent?.body else {
            Issue.record("差分にならない: \(String(describing: document.diff?.content))")
            return
        }
        #expect(diff.oldLines == ["a", "b"])
        #expect(diff.newLines == ["a", "B"])
        #expect(client.blobReads.last == FakeBlobRead(source: .index, path: "a.txt", form: .workingTree))
        await close(session)
    }

    /// インデックス対 HEAD は両側を生の blob で読む。ステージした名前変更は HEAD 側を元のパスで読む
    @Test func indexAgainstHeadReadsTheOriginalPath() async throws {
        client.setStatus(status([tracked("new.txt", originalPath: "old.txt", similarity: 80, staged: .renamed, unstaged: nil)]))
        client.setBlob(.head, "old.txt", "a\n")
        client.setBlob(.index, "new.txt", "a\nb\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(path("new.txt"), comparison: .indexToHead, presentation: .preview)
        await session.waitForPendingDiffs()

        #expect(newLines(document) == ["a", "b"])
        #expect(document.diff?.loadedContent?.notes == [.renamed(from: RepoPath("old.txt"), similarity: 80)])
        #expect(client.blobReads.suffix(2) == [
            FakeBlobRead(source: .head, path: "old.txt", form: .stored),
            FakeBlobRead(source: .index, path: "new.txt", form: .stored),
        ])
        await close(session)
    }

    /// 状態を読み直すと（作業ツリーかインデックスの変化）、選択中の差分を計算し直す。その間は前の内容のまま
    @Test func repositoryChangesRecomputeTheSelectedDiff() async throws {
        client.setStatus(status([tracked("a.txt")]))
        client.setBlob(.index, "a.txt", "a\n")
        files.setFile("a.txt", "a\nb\n")
        let session = try await startTrustedSession()
        let document = session.documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .preview)
        await session.waitForPendingDiffs()
        #expect(newLines(document) == ["a", "b"])

        files.setFile("a.txt", "a\nb\nc\n", modificationSeconds: 2)
        let before = client.statusCount
        session.repository.refresh()
        await client.waitForStatusCalls(before + 1)
        await waitUntil { newLines(document) == ["a", "b", "c"] }

        #expect(newLines(document) == ["a", "b", "c"])
        await close(session)
    }

    /// リポジトリが読み込み済みでなければ、計算せずに失敗にする
    @Test func diffNeedsALoadedRepository() async throws {
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        let document = session.documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .preview)

        guard case .failed(let error) = document.diff?.content else {
            Issue.record("失敗にならない: \(String(describing: document.diff?.content))")
            return
        }
        #expect(error as? RepositoryError == .notAvailable)
        #expect(client.blobReads.isEmpty)
    }

    /// 旧側が LFS のポインタなら、smudge のフィルタを通さず、作業ツリーの実体もポインタにして比べる（DF-17）
    @Test func lfsPointersAreComparedWithoutSmudging() async throws {
        let oldPointer = DiffTabComputer.lfsPointer(of: Data("old payload\n".utf8))
        client.setStatus(status([tracked("big.bin")]))
        client.setBlob(.index, "big.bin", String(decoding: oldPointer, as: UTF8.self))
        client.setFilteredBlob(.index, "big.bin", "old payload\n")
        files.setFile("big.bin", "new payload\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(path("big.bin"), comparison: .workingTreeToIndex, presentation: .preview)
        await session.waitForPendingDiffs()

        let content = try #require(document.diff?.loadedContent)
        #expect(content.notes == [.lfsPointer])
        guard case .text(let diff) = content.body else {
            Issue.record("差分にならない: \(content.body)")
            return
        }
        #expect(diff.oldLines[1] == "oid sha256:" + (GitParser.lfsPointer(oldPointer)?.oid ?? ""))
        #expect(diff.newLines[1] == "oid sha256:" + (GitParser.lfsPointer(DiffTabComputer.lfsPointer(of: Data("new payload\n".utf8)))?.oid ?? ""))
        #expect(diff.newLines[2] == "size 12")
        #expect(!client.blobReads.contains { $0.form == .workingTree })
        await close(session)
    }

    /// 内容が変わっていない LFS のファイルは、ポインタが同じなので変更なしになる
    @Test func unchangedLFSPayloadIsIdentical() async throws {
        let payload = Data("same payload\n".utf8)
        client.setStatus(status([tracked("big.bin")]))
        client.setBlob(.head, "big.bin", String(decoding: DiffTabComputer.lfsPointer(of: payload), as: UTF8.self))
        files.setFile("big.bin", "same payload\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(path("big.bin"), comparison: .workingTreeToHead, presentation: .preview)
        await session.waitForPendingDiffs()

        guard case .identical = document.diff?.loadedContent?.body else {
            Issue.record("変更なしにならない: \(String(describing: document.diff?.content))")
            return
        }
        await close(session)
    }

    /// シンボリックリンクは、両側ともリンク先のパスの文字列で比べる。旧側はフィルタを通さない。壊れたリンクも読める
    @Test func symbolicLinksCompareTargets() async throws {
        client.setStatus(status([tracked("link", modes: (.symbolicLink, .symbolicLink, .symbolicLink))]))
        client.setBlob(.index, "link", "old/target")
        client.setFilteredBlob(.index, "link", "filtered")
        files.setSymbolicLink("link", to: "new/missing-target")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(path("link"), comparison: .workingTreeToIndex, presentation: .preview)
        await session.waitForPendingDiffs()

        guard case .text(let diff) = document.diff?.loadedContent?.body else {
            Issue.record("差分にならない: \(String(describing: document.diff?.content))")
            return
        }
        #expect(diff.oldLines == ["old/target"])
        #expect(diff.newLines == ["new/missing-target"])
        #expect(!client.blobReads.contains { $0.form == .workingTree })
        await close(session)
    }

    /// 閉じたタブの計算の結果は捨てる
    @Test func closingCancelsTheComputation() async throws {
        client.setStatus(status([tracked("a.txt")]))
        client.setBlob(.index, "a.txt", "a\n")
        files.setFile("a.txt", "a\nb\n")
        files.hold("a.txt")
        let session = try await startTrustedSession()
        let document = session.documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .preview)
        await files.waitUntilHeld("a.txt")

        session.documents.close(document)
        files.release("a.txt")
        await session.waitForPendingDiffs()

        #expect(document.diff?.loadedContent == nil)
        await close(session)
    }
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
