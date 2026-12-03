import Foundation
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

/// 開いている文書の一覧（設計 2.5。仕様 ED-01、ED-06、ED-10、FT-01、WS-05）。
@MainActor
struct OpenDocumentsTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    private func makeDocuments(maximumFileSize: Int64 = OpenDocuments.defaultMaximumFileSize) -> OpenDocuments {
        OpenDocuments(content: contents, maximumFileSize: maximumFileSize, makeTextDocument: factory.make)
    }

    /// `files` を置いた一覧
    private func makeDocuments(files: [String]) -> OpenDocuments {
        for file in files {
            contents.setFile(file, "contents of \(file)\n")
        }
        return makeDocuments()
    }

    private func paths(_ documents: OpenDocuments) -> [String] {
        documents.documents.map(\.path.description)
    }

    private func text(of document: OpenDocument) -> String? {
        document.textDocument?.buffer.string
    }

    // MARK: - 開く

    @Test func openingAPreviewLoadsItAsText() async {
        let documents = makeDocuments(files: ["a.txt"])

        let document = documents.open(path("a.txt"), presentation: .preview)
        #expect(document.isPreview)
        #expect(documents.selected === document)
        #expect(documents.preview === document)
        if case .loading = document.content {} else { Issue.record("読み込み中になっていない: \(document.content)") }

        await documents.waitForPendingLoads()
        #expect(text(of: document) == "contents of a.txt\n")
        #expect(document.textDocument?.diskFingerprint == DiskFingerprint(
            contents: Data("contents of a.txt\n".utf8),
            stamp: FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 18)
        ))
    }

    /// 別のファイルをプレビューすると、プレビュータブが同じ位置で置き換わる（ED-10）
    @Test func previewReplacesThePreviewTabInPlace() async {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt", "d.txt"])
        documents.open(path("a.txt"), presentation: .pinned)
        let b = documents.open(path("b.txt"), presentation: .preview)
        documents.open(path("c.txt"), presentation: .pinned)
        documents.select(b)

        let d = documents.open(path("d.txt"), presentation: .preview)

        #expect(paths(documents) == ["a.txt", "d.txt", "c.txt"])
        #expect(documents.preview === d)
        #expect(documents.selected === d)
        #expect(documents.document(at: path("b.txt")) == nil)
    }

    /// シングルクリックを続けてもタブは 1 つのまま中身が変わる
    @Test func successivePreviewsKeepASingleTab() async {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt"])
        for file in ["a.txt", "b.txt", "c.txt"] {
            documents.open(path(file), presentation: .preview)
        }
        await documents.waitForPendingLoads()

        #expect(paths(documents) == ["c.txt"])
        #expect(documents.selected.flatMap(text(of:)) == "contents of c.txt\n")
    }

    /// シングルクリックの後のダブルクリック（プレビュー、固定の順に要求が届く）で固定になり、
    /// 次のシングルクリックで別のタブが増える
    @Test func doubleClickPinsAndNextPreviewAddsATab() {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        let a = documents.open(path("a.txt"), presentation: .preview)
        #expect(documents.open(path("a.txt"), presentation: .pinned) === a)
        #expect(!a.isPreview)
        #expect(documents.preview == nil)

        let b = documents.open(path("b.txt"), presentation: .preview)

        #expect(paths(documents) == ["a.txt", "b.txt"])
        #expect(b.isPreview)
        #expect(!a.isPreview)
    }

    /// 固定のタブで開いているファイルをプレビューしても、新しいプレビュータブを作らず、そのタブを選ぶ
    @Test func previewingAPinnedFileSelectsItsTab() {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        let c = documents.open(path("c.txt"), presentation: .preview)
        documents.open(path("b.txt"), presentation: .pinned)

        #expect(documents.open(path("a.txt"), presentation: .preview) === a)

        #expect(paths(documents) == ["a.txt", "c.txt", "b.txt"])
        #expect(documents.selected === a)
        #expect(!a.isPreview)
        #expect(documents.preview === c)
    }

    /// プレビュー中のファイルをもう一度プレビューしても、タブは変わらない
    @Test func previewingThePreviewAgainKeepsIt() {
        let documents = makeDocuments(files: ["a.txt"])
        let a = documents.open(path("a.txt"), presentation: .preview)
        #expect(documents.open(path("a.txt"), presentation: .preview) === a)
        #expect(a.isPreview)
        #expect(documents.documents.count == 1)
    }

    /// 新しいタブは選択中のタブの右に入る
    @Test func newTabsAreInsertedRightOfTheSelection() {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        documents.open(path("b.txt"), presentation: .pinned)
        documents.open(path("c.txt"), presentation: .pinned)
        documents.select(a)

        documents.open(path("d.txt"), presentation: .pinned)
        documents.open(path("e.txt"), presentation: .preview)

        #expect(paths(documents) == ["a.txt", "d.txt", "e.txt", "b.txt", "c.txt"])
    }

    // MARK: - 固定

    @Test func pinningAPreviewKeepsItWhenAnotherFileIsPreviewed() {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        let a = documents.open(path("a.txt"), presentation: .preview)
        documents.pin(a)
        #expect(!a.isPreview)

        documents.open(path("b.txt"), presentation: .preview)
        #expect(paths(documents) == ["a.txt", "b.txt"])
    }

    /// 編集するとプレビューが固定になり、置き換えで編集が失われない（ED-10）
    @Test func editingPinsThePreview() async {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        let a = documents.open(path("a.txt"), presentation: .preview)
        await documents.waitForPendingLoads()
        a.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "edited ")
        documents.documentWasEdited(a)
        #expect(!a.isPreview)

        documents.open(path("b.txt"), presentation: .preview)

        #expect(paths(documents) == ["a.txt", "b.txt"])
        #expect(text(of: a) == "edited contents of a.txt\n")
    }

    // MARK: - 選ぶ

    @Test func nextAndPreviousWrapAround() {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        let b = documents.open(path("b.txt"), presentation: .pinned)
        let c = documents.open(path("c.txt"), presentation: .pinned)

        documents.selectNext()
        #expect(documents.selected === a)
        documents.selectNext()
        #expect(documents.selected === b)
        documents.selectPrevious()
        documents.selectPrevious()
        #expect(documents.selected === c)
    }

    @Test func nextOnEmptyListDoesNothing() {
        let documents = makeDocuments()
        documents.selectNext()
        documents.selectPrevious()
        #expect(documents.selected == nil)
    }

    // MARK: - 閉じる

    @Test func closingTheSelectedTabSelectsTheRightNeighborThenTheLeft() {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        let b = documents.open(path("b.txt"), presentation: .pinned)
        let c = documents.open(path("c.txt"), presentation: .pinned)
        documents.select(b)

        documents.close(b)
        #expect(documents.selected === c)
        documents.close(c)
        #expect(documents.selected === a)
        documents.close(a)
        #expect(documents.selected == nil)
        #expect(documents.documents.isEmpty)
    }

    @Test func closingAnotherTabKeepsTheSelection() {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        let b = documents.open(path("b.txt"), presentation: .pinned)

        documents.close(a)

        #expect(documents.selected === b)
        #expect(paths(documents) == ["b.txt"])
    }

    // MARK: - 中身の種類（ED-06、計画 8.3 の G1）

    @Test func binaryFileIsNotOpenedAsText() async {
        let documents = makeDocuments()
        contents.setFile("image.png", bytes: [0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0x0D])

        let document = documents.open(path("image.png"), presentation: .preview)
        await documents.waitForPendingLoads()

        if case .binary = document.content {} else { Issue.record("バイナリにならなかった: \(document.content)") }
        #expect(factory.madeTexts.isEmpty)
    }

    @Test func undecodableFileIsNotOpenedAsText() async {
        let documents = makeDocuments()
        // Latin-1 の "café" と、Shift_JIS・EUC-JP でも読めないバイト
        contents.setFile("latin1.txt", bytes: [0x63, 0x61, 0x66, 0xE9, 0x0A, 0xFF, 0xFE, 0xFD])

        let document = documents.open(path("latin1.txt"), presentation: .preview)
        await documents.waitForPendingLoads()

        if case .undecodable = document.content {} else { Issue.record("復号できない扱いにならなかった: \(document.content)") }
    }

    @Test func missingFileFails() async {
        let documents = makeDocuments()
        let document = documents.open(path("missing.txt"), presentation: .preview)
        await documents.waitForPendingLoads()

        if case .failed(let error) = document.content {
            #expect(error == .itemNotFound(path("missing.txt")))
        } else {
            Issue.record("失敗にならなかった: \(document.content)")
        }
    }

    @Test func fileOverTheLimitFails() async {
        let documents = makeDocuments(maximumFileSize: 4)
        contents.setFile("big.txt", "12345")
        let document = documents.open(path("big.txt"), presentation: .pinned)
        await documents.waitForPendingLoads()

        if case .failed(let error) = document.content {
            #expect(error == .fileTooLarge(path("big.txt"), size: 5))
        } else {
            Issue.record("失敗にならなかった: \(document.content)")
        }
    }

    /// 読めなかったタブは、もう一度開く要求で読み直す
    @Test func failedTabIsReloadedWhenOpenedAgain() async {
        let documents = makeDocuments()
        let document = documents.open(path("late.txt"), presentation: .preview)
        await documents.waitForPendingLoads()
        contents.setFile("late.txt", "now\n")

        #expect(documents.open(path("late.txt"), presentation: .preview) === document)
        await documents.waitForPendingLoads()

        #expect(text(of: document) == "now\n")
    }

    // MARK: - 読み込みのキャンセル（NFR-04）

    /// プレビューが置き換わったら、前のファイルの読み込みの結果は捨てる
    @Test func lateResultOfAReplacedPreviewIsDiscarded() async {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        contents.hold("a.txt")
        let a = documents.open(path("a.txt"), presentation: .preview)
        await contents.waitUntilHeld("a.txt")

        let b = documents.open(path("b.txt"), presentation: .preview)
        contents.release("a.txt")
        await documents.waitForPendingLoads()

        if case .loading = a.content {} else { Issue.record("閉じたタブに結果が写った: \(a.content)") }
        #expect(factory.madeTexts == ["contents of b.txt\n"])
        #expect(text(of: b) == "contents of b.txt\n")
        #expect(paths(documents) == ["b.txt"])
    }

    @Test func lateResultOfAClosedTabIsDiscarded() async {
        let documents = makeDocuments(files: ["a.txt"])
        contents.hold("a.txt")
        let a = documents.open(path("a.txt"), presentation: .pinned)
        await contents.waitUntilHeld("a.txt")

        documents.close(a)
        contents.release("a.txt")
        await documents.waitForPendingLoads()

        #expect(factory.madeTexts.isEmpty)
    }

    /// セッションの終了で読み込みを止める。止めたタブは、次に選ばれたときに読み直す
    @Test func cancellingLoadsLeavesTabsUnloaded() async {
        let documents = makeDocuments(files: ["a.txt"])
        contents.hold("a.txt")
        let a = documents.open(path("a.txt"), presentation: .pinned)
        await contents.waitUntilHeld("a.txt")

        documents.cancelLoading()
        contents.release("a.txt")
        await documents.waitForPendingLoads()

        if case .notLoaded = a.content {} else { Issue.record("読み込みが止まっていない: \(a.content)") }
        #expect(factory.madeTexts.isEmpty)
    }

    // MARK: - セッションとの接続（設計 2.5）

    @Test func sessionHandsOpenRequestsToItsDocuments() async {
        let factory = FakeTextDocumentFactory()
        let session = WorkspaceSession(
            rootURL: URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory),
            host: FakeWorkspaceHost(), clock: ManualClock(), makeTextDocument: factory.make
        )
        #expect(session.fileOpenHandler === session.documents)

        session.requestOpen(FileOpenRequest(path: path("a.txt"), presentation: .preview))

        #expect(session.documents.documents.map(\.path) == [path("a.txt")])
        #expect(session.documents.preview?.path == path("a.txt"))
        session.close()
        await session.documents.waitForPendingLoads()
    }

    // MARK: - 状態の保存と復元（WS-05、設計 7.2）

    @Test func stateReflectsTabsSelectionPreviewAndViewState() {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        documents.open(path("b.txt"), presentation: .preview)
        a.recordViewState(TextViewState(selection: 3..<5, firstVisibleLine: 2))

        #expect(documents.state == OpenDocumentsState(
            tabs: [
                OpenDocumentTabState(path: path("a.txt"), isPreview: false, viewState: TextViewState(selection: 3..<5, firstVisibleLine: 2)),
                OpenDocumentTabState(path: path("b.txt"), isPreview: true),
            ],
            selectedPath: path("b.txt")
        ))
    }

    @Test func restoreKeepsOrderSelectionPreviewAndViewStateAndReadsOnlyTheSelectedTab() async {
        let documents = makeDocuments(files: ["a.txt", "b.txt", "c.txt"])
        let viewState = TextViewState(selection: 4..<4, firstVisibleLine: 1)
        await documents.restore(OpenDocumentsState(
            tabs: [
                OpenDocumentTabState(path: path("c.txt")),
                OpenDocumentTabState(path: path("a.txt"), viewState: viewState),
                OpenDocumentTabState(path: path("b.txt"), isPreview: true),
            ],
            selectedPath: path("a.txt")
        ))
        await documents.waitForPendingLoads()

        #expect(paths(documents) == ["c.txt", "a.txt", "b.txt"])
        #expect(documents.selected?.path == path("a.txt"))
        #expect(documents.selected?.viewState == viewState)
        #expect(documents.preview?.path == path("b.txt"))
        // ファイルを全部同時に読まない。選択中のタブだけを読む
        #expect(contents.reads == [path("a.txt")])
        if case .notLoaded = documents.documents[0].content {} else { Issue.record("選ばれていないタブを読んだ") }

        // ほかのタブは選ばれたときに読む
        documents.select(documents.documents[0])
        await documents.waitForPendingLoads()
        #expect(contents.reads == [path("a.txt"), path("c.txt")])
        #expect(text(of: documents.documents[0]) == "contents of c.txt\n")
    }

    /// 存在しなくなったファイルと、通常のファイルでなくなったもののタブは復元しない。権限などで確かめられないものは残す
    @Test func restoreDropsTabsOfMissingFiles() async {
        let documents = makeDocuments(files: ["a.txt", "c.txt"])
        contents.setStampFailure(.notARegularFile(path("dir")), for: "dir")
        contents.setStampFailure(.permissionDenied(path("locked.txt")), for: "locked.txt")

        await documents.restore(OpenDocumentsState(
            tabs: ["a.txt", "missing.txt", "dir", "locked.txt", "c.txt"].map { OpenDocumentTabState(path: path($0)) },
            selectedPath: path("a.txt")
        ))

        #expect(paths(documents) == ["a.txt", "locked.txt", "c.txt"])
        await documents.waitForPendingLoads()
    }

    /// 選択中のタブが除かれたら、保存した並びで次にあったタブを、なければ最後のタブを選ぶ
    @Test(arguments: [("b.txt", "c.txt"), ("d.txt", "c.txt")])
    func restoreSelectsTheNextTabWhenTheSelectedOneIsGone(selected: String, expected: String) async {
        let documents = makeDocuments(files: ["a.txt", "c.txt"])
        await documents.restore(OpenDocumentsState(
            tabs: ["a.txt", "b.txt", "c.txt", "d.txt"].map { OpenDocumentTabState(path: path($0)) },
            selectedPath: path(selected)
        ))

        #expect(documents.selected?.path == path(expected))
        await documents.waitForPendingLoads()
    }

    @Test func restoreWithAllFilesMissingLeavesNoTabs() async {
        let documents = makeDocuments()
        await documents.restore(OpenDocumentsState(tabs: [OpenDocumentTabState(path: path("gone.txt"))], selectedPath: path("gone.txt")))
        #expect(documents.documents.isEmpty)
        #expect(documents.selected == nil)
    }

    /// 開いているタブがあれば、復元しない（編集中の文書を捨てない）
    @Test func restoreDoesNothingWhenTabsAreOpen() async {
        let documents = makeDocuments(files: ["a.txt", "b.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)

        await documents.restore(OpenDocumentsState(tabs: [OpenDocumentTabState(path: path("b.txt"))], selectedPath: path("b.txt")))

        #expect(documents.documents.count == 1)
        #expect(documents.documents.first === a)
        await documents.waitForPendingLoads()
    }

    @Test func recordingTheSameViewStateKeepsTheValue() {
        let documents = makeDocuments(files: ["a.txt"])
        let a = documents.open(path("a.txt"), presentation: .pinned)
        let state = TextViewState(selection: 1..<2, firstVisibleLine: 0)
        a.recordViewState(state)
        a.recordViewState(state)
        #expect(a.viewState == state)
    }
}
