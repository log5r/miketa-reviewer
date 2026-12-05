import DiffCore
import Foundation
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }

private func text(_ content: DiffTabContent?) -> TextDiff? {
    guard case .text(let diff) = content?.body else { return nil }
    return diff
}

// MARK: - 計算

/// ディスクの内容とエディタのバッファの比較（T51。設計 2.5 の「ディスクとの比較のタブ」。仕様 DF-19）
struct DiskComparisonComputerTests {
    private func compute(
        disk: Data?, buffer: String, format: TextFormat = .utf8, allowsLargeFile: Bool = false
    ) async throws -> DiffTabContent {
        try await DiskComparisonComputer.compute(.init(disk: disk, buffer: buffer, bufferFormat: format, allowsLargeFile: allowsLargeFile))
    }

    private func compute(disk: String?, buffer: String) async throws -> DiffTabContent {
        try await compute(disk: disk.map { Data($0.utf8) }, buffer: buffer)
    }

    /// 旧側がディスク、新側がバッファ。表示用の行は改行を除く
    @Test func diskIsOldAndBufferIsNew() async throws {
        let content = try await compute(disk: "a\nb\n", buffer: "a\nB\nc\n")
        let diff = try #require(text(content))
        #expect(diff.oldLines == ["a", "b"])
        #expect(diff.newLines == ["a", "B", "c"])
        #expect(diff.diff.lines.changes == [LineChange(old: 1..<2, new: 1..<3)])
        #expect(content.notes.isEmpty)
        #expect(content.editBasis == nil)
    }

    @Test func sameTextIsIdentical() async throws {
        if case .identical = try await compute(disk: "a\n", buffer: "a\n").body {} else { Issue.record("同じ本文が変更なしにならない") }
        if case .identical = try await compute(disk: nil, buffer: "").body {} else { Issue.record("両側が空なのに変更なしにならない") }
    }

    /// Unicode の正規化だけが違う本文（合成済みと分解）は、保存の内容が違うので変更として出す
    @Test func normalizationDifferenceIsAChange() async throws {
        let content = try await compute(disk: "caf\u{E9}\n", buffer: "cafe\u{301}\n")
        let diff = try #require(text(content))
        #expect(diff.diff.lines.changes == [LineChange(old: 0..<1, new: 0..<1)])
    }

    /// 本文が同じでも、保存の形式がディスクと違えば注記に出す
    @Test func formatDifferenceIsNotedEvenWhenTextIsSame() async throws {
        let disk = Data([0xEF, 0xBB, 0xBF] + Array("a\n".utf8))
        let content = try await compute(disk: disk, buffer: "a\n", format: .utf8)
        guard case .identical = content.body else {
            Issue.record("変更なしにならない: \(content.body)")
            return
        }
        #expect(content.notes == [.encodingDiffers(old: TextFormat(encoding: .utf8, hasByteOrderMark: true), new: .utf8)])
    }

    /// ディスクにファイルがなければ、旧側は空（全行が追加）
    @Test func missingFileIsEmpty() async throws {
        let diff = try #require(text(try await compute(disk: nil, buffer: "a\nb\n")))
        #expect(diff.oldLines.isEmpty)
        #expect(diff.newLines == ["a", "b"])
    }

    @Test func binaryDiskHasNoTextDiff() async throws {
        let content = try await compute(disk: Data([0x00, 0x01, 0x02, 0x00]), buffer: "a\n")
        guard case .binary(let oldSize, let newSize) = content.body else {
            Issue.record("バイナリにならない: \(content.body)")
            return
        }
        #expect(oldSize == 4)
        #expect(newSize == 2)
    }

    /// 改行コードの違いは注記に出す。行の本文は改行を除いて比べる
    @Test func lineEndingDifferenceIsNoted() async throws {
        let content = try await compute(disk: "a\r\nb\r\n", buffer: "a\nb\nc\n")
        #expect(content.notes == [.lineEndingDiffers(old: .crlf, new: .lf)])
        let diff = try #require(text(content))
        #expect(diff.oldLines == ["a", "b"])
        #expect(diff.newLines == ["a", "b", "c"])
    }

    /// 閾値を超えたら計算せず、「差分を表示」の後は計算する
    @Test func largeContentsWaitForRequest() async throws {
        let line = String(repeating: "x", count: 1_000) + "\n"
        let disk = String(repeating: line, count: 3_000)
        let buffer = disk + String(repeating: line, count: 2_000)
        guard case .tooLarge(let oldSize, let newSize) = try await compute(disk: disk, buffer: buffer).body else {
            Issue.record("閾値で止まらない")
            return
        }
        #expect(oldSize == disk.utf8.count)
        #expect(newSize == buffer.utf8.count)
        let allowed = try #require(text(try await compute(disk: Data(disk.utf8), buffer: buffer, allowsLargeFile: true)))
        #expect(allowed.newLines.count == 5_000)
    }
}

// MARK: - タブ

/// ディスクとの比較のタブの開き方、計算し直しの契機、エディタのタブとの関係（T51。設計 2.5、計画 2 の 8.4 の H8）
@MainActor
struct DiskComparisonTabTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    private func makeDocuments() -> OpenDocuments {
        OpenDocuments(content: contents, makeTextDocument: factory.make)
    }

    /// `string` のファイルをエディタの固定のタブで開き、読み終えるまで待つ
    private func open(_ name: String, _ string: String, in documents: OpenDocuments) async throws -> (OpenDocument, FakeTextBuffer) {
        contents.setFile(name, string)
        let document = documents.open(path(name), presentation: .pinned)
        await documents.waitForPendingLoads()
        let buffer = try #require(document.textDocument?.buffer as? FakeTextBuffer)
        return (document, buffer)
    }

    /// 利用者の編集を模す（アプリは `textDidChange` で `documentWasEdited(_:)` を呼ぶ）
    private func edit(_ buffer: FakeTextBuffer, _ editor: OpenDocument, in documents: OpenDocuments, _ range: Range<Int>, with string: String) {
        buffer.undoableReplace(range, with: string)
        documents.documentWasEdited(editor)
    }

    private func lines(_ document: OpenDocument) -> (old: [String], new: [String])? {
        text(document.diff?.loadedContent).map { ($0.oldLines, $0.newLines) }
    }

    /// エディタのタブの右に固定で開いて選び、ディスク（旧）とバッファ（新）を比べる。エディタと Git の差分のタブとは別
    @Test func opensPinnedAndComparesDiskWithBuffer() async throws {
        let documents = makeDocuments()
        let (editor, buffer) = try await open("a.txt", "one\ntwo\n", in: documents)
        let other = documents.open(path("b.txt"), presentation: .pinned)
        documents.select(editor)
        edit(buffer, editor, in: documents, 4..<7, with: "TWO")

        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()

        #expect(comparison.kind == .diskComparison)
        #expect(comparison.diff?.comparison == nil)
        #expect(!comparison.isPreview)
        #expect(documents.selected === comparison)
        #expect(documents.documents.map { ObjectIdentifier($0) } == [editor, comparison, other].map { ObjectIdentifier($0) })
        #expect(documents.document(at: path("a.txt")) === editor)
        #expect(documents.diffDocument(at: path("a.txt")) == nil)
        #expect(documents.diskComparisonDocument(at: path("a.txt")) === comparison)
        #expect(lines(comparison)?.old == ["one", "two"])
        #expect(lines(comparison)?.new == ["one", "TWO"])
        // もう一度開くと同じタブを選ぶ
        documents.select(editor)
        #expect(documents.openDiskComparison(for: editor) === comparison)
        #expect(documents.documents.count == 3)
    }

    /// エディタのタブでなければ開かない
    @Test func onlyEditorTabsCanBeCompared() async throws {
        let documents = makeDocuments()
        let (editor, _) = try await open("a.txt", "one\n", in: documents)
        let gitDiff = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .pinned)
        let comparison = try #require(documents.openDiskComparison(for: editor))

        #expect(documents.openDiskComparison(for: gitDiff) == nil)
        #expect(documents.openDiskComparison(for: comparison) == nil)
        documents.close(editor)
        #expect(documents.openDiskComparison(for: editor) == nil)
    }

    /// 選択中なら、エディタの編集ですぐに計算し直す
    @Test func editRecomputesTheSelectedComparison() async throws {
        let documents = makeDocuments()
        let (editor, buffer) = try await open("a.txt", "one\n", in: documents)
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()
        if case .identical = comparison.diff?.loadedContent?.body {} else { Issue.record("変更なしにならない") }

        // 選択中の比較のタブの裏で本文が変わる（自動の読み直しのアンドゥなど）
        edit(buffer, editor, in: documents, 0..<0, with: "zero\n")
        await documents.waitForPendingDiskComparisons()

        #expect(lines(comparison)?.new == ["zero", "one"])
    }

    /// 選ばれていない間の編集では計算せず、選ばれたときに計算し直す（前の内容を見せたまま）
    @Test func unselectedComparisonIsRecomputedWhenSelected() async throws {
        let documents = makeDocuments()
        let (editor, buffer) = try await open("a.txt", "one\n", in: documents)
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()
        documents.select(editor)
        let readsBefore = contents.reads

        edit(buffer, editor, in: documents, 0..<3, with: "ONE")
        await documents.waitForPendingDiskComparisons()
        #expect(contents.reads == readsBefore)
        if case .identical = comparison.diff?.loadedContent?.body {} else { Issue.record("選ばれていないのに計算し直した") }

        documents.select(comparison)
        // 計算し直す間は前の内容のまま（読み込み中にしない）
        #expect(comparison.diff?.loadedContent != nil)
        await documents.waitForPendingDiskComparisons()
        #expect(lines(comparison)?.old == ["one"])
        #expect(lines(comparison)?.new == ["ONE"])
    }

    /// 作業ツリーの変化（同じパス）で計算し直す。Git の状態の読み直しでは計算し直さない
    @Test func diskChangeRecomputesButRepositoryInvalidationDoesNot() async throws {
        let documents = makeDocuments()
        let (editor, buffer) = try await open("a.txt", "one\n", in: documents)
        edit(buffer, editor, in: documents, 0..<3, with: "mine")
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()
        #expect(lines(comparison)?.old == ["one"])

        let readsBefore = contents.reads
        documents.invalidateDiffs()
        await documents.waitForPendingDiskComparisons()
        #expect(contents.reads == readsBefore)

        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await documents.waitForPendingDiskChecks()
        await documents.waitForPendingDiskComparisons()

        #expect(editor.diskStatus == .conflict)
        #expect(lines(comparison)?.old == ["agent"])
        #expect(lines(comparison)?.new == ["mine"])
    }

    /// 衝突が解けてもタブは閉じない。「自分の変更を保持」では内容が変わらず、「ディスクの内容を読み込む」では変更なしになる
    @Test func conflictResolutionKeepsTheTab() async throws {
        let documents = makeDocuments()
        let (editor, buffer) = try await open("a.txt", "one\n", in: documents)
        edit(buffer, editor, in: documents, 0..<3, with: "mine")
        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await documents.waitForPendingDiskChecks()
        #expect(editor.diskStatus == .conflict)
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()

        await documents.keepLocalChanges(editor)
        await documents.waitForPendingDiskComparisons()
        #expect(!comparison.isClosed)
        #expect(lines(comparison)?.old == ["agent"])
        #expect(lines(comparison)?.new == ["mine"])

        #expect(await documents.reloadFromDisk(editor) == .reloaded)
        await documents.waitForPendingDiskComparisons()
        #expect(!comparison.isClosed)
        if case .identical = comparison.diff?.loadedContent?.body {} else {
            Issue.record("読み込んだ後に変更なしにならない: \(String(describing: comparison.diff?.content))")
        }
    }

    /// エディタのタブを閉じたら、同じパスの比較のタブも閉じる。比較のタブを閉じてもエディタのタブは残る
    @Test func closingTheEditorClosesTheComparison() async throws {
        let documents = makeDocuments()
        let (editor, _) = try await open("a.txt", "one\n", in: documents)
        let (other, _) = try await open("b.txt", "b\n", in: documents)
        let comparison = try #require(documents.openDiskComparison(for: editor))
        documents.close(comparison)
        #expect(!editor.isClosed)

        let again = try #require(documents.openDiskComparison(for: editor))
        documents.select(editor)
        documents.close(editor)

        #expect(again.isClosed)
        #expect(documents.documents.map { ObjectIdentifier($0) } == [ObjectIdentifier(other)])
        #expect(documents.selected === other)
    }

    /// エディタの文書がテキストでなくなったら、計算できないことを示す
    @Test func nonTextEditorCannotBeCompared() async throws {
        let documents = makeDocuments()
        let (editor, _) = try await open("a.txt", "one\n", in: documents)
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()

        // 未変更の文書は自動で読み直され、バイナリになる
        contents.setFile("a.txt", bytes: [0x00, 0x01, 0x02], modificationSeconds: 50)
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await documents.waitForPendingDiskChecks()
        await documents.waitForPendingDiskComparisons()

        guard case .binary = editor.content else {
            Issue.record("エディタがバイナリにならない: \(editor.content)")
            return
        }
        guard case .failed(let error) = comparison.diff?.content else {
            Issue.record("失敗にならない: \(String(describing: comparison.diff?.content))")
            return
        }
        #expect(error as? DiskComparisonError == .editorUnavailable)
    }

    /// 保存しない。選択中なら、同じパスのエディタのタブを選択中として保存する
    @Test func comparisonIsNotSaved() async throws {
        let documents = makeDocuments()
        let (editor, _) = try await open("a.txt", "one\n", in: documents)
        documents.openDiff(path("a.txt"), comparison: .indexToHead, presentation: .pinned)
        documents.select(editor)
        documents.openDiskComparison(for: editor)

        let state = documents.state

        #expect(state.tabs == [
            OpenDocumentTabState(path: path("a.txt")),
            OpenDocumentTabState(path: path("a.txt"), diff: .indexToHead),
        ])
        #expect(state.selectedPath == path("a.txt"))
        #expect(!state.selectedIsDiff)
    }

    /// 名前変更・移動では、エディタのタブと一緒に付け替えて計算し直す
    @Test func relocationMovesTheComparison() async throws {
        let documents = makeDocuments()
        let (editor, buffer) = try await open("a.txt", "one\n", in: documents)
        edit(buffer, editor, in: documents, 0..<3, with: "mine")
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()
        contents.setFile("c.txt", "one\n")

        documents.relocate(for: PathMove(source: path("a.txt"), destination: path("c.txt")))
        await documents.waitForPendingDiskComparisons()

        #expect(editor.path == path("c.txt"))
        #expect(comparison.path == path("c.txt"))
        #expect(lines(comparison)?.new == ["mine"])
        #expect(documents.diskComparisonDocument(at: path("c.txt")) === comparison)
    }

    /// 一覧で比較のタブがエディタのタブより前にあっても、付け替えた後のエディタと比べる
    @Test func relocationComparesWithTheRelocatedEditorAhead() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\n")
        let gitDiff = documents.openDiff(path("a.txt"), comparison: .workingTreeToIndex, presentation: .pinned)
        let (editor, buffer) = try await open("a.txt", "one\n", in: documents)
        edit(buffer, editor, in: documents, 0..<3, with: "mine")
        documents.select(gitDiff)
        let comparison = try #require(documents.openDiskComparison(for: editor))
        await documents.waitForPendingDiskComparisons()
        #expect(documents.documents.map { ObjectIdentifier($0) } == [gitDiff, comparison, editor].map { ObjectIdentifier($0) })
        contents.setFile("c.txt", "one\n")

        documents.relocate(for: PathMove(source: path("a.txt"), destination: path("c.txt")))
        await documents.waitForPendingDiskComparisons()

        #expect(comparison.path == path("c.txt"))
        #expect(lines(comparison)?.old == ["one"])
        #expect(lines(comparison)?.new == ["mine"])
    }
}
