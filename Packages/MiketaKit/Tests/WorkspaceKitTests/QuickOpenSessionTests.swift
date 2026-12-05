import Foundation
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

/// セッションとファイル名の索引、クイックオープンから開く要求（設計 2.5、T20）。
@MainActor
struct QuickOpenSessionTests {
    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)

    @Test func sessionBuildsTheIndexWhenStartedAndStopsItWhenClosed() async throws {
        let host = FakeWorkspaceHost()
        let clock = ManualClock()
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        #expect(session.fileIndex.state == .idle)

        session.start()
        await waitUntil { session.fileIndex.state == .ready }
        #expect(session.fileIndex.state == .ready)

        // 作業ツリーの変化は索引にも届く（偽のホストの走査は空なので、変化だけで入る）
        host.addFile("new.swift")
        host.emit([FileSystemEvent(path: path("new.swift"), scope: .item)])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        await waitUntil { session.fileIndex.fileCount == 1 }
        #expect(try await session.fileIndex.search("new").map(\.path) == [path("new.swift")])

        session.close()
        #expect(session.fileIndex.state == .stopped)
        await session.waitUntilClosed()
    }

    /// 既定ではフォーカスを求めない（ツリーから開くとき）
    @Test func openRequestsDoNotMoveFocusByDefault() {
        let documents = OpenDocuments(content: FakeFileContents(), makeTextDocument: FakeTextDocumentFactory().make)
        documents.handleOpenRequest(FileOpenRequest(path: path("a.txt"), presentation: .preview))
        documents.handleOpenRequest(FileOpenRequest(path: path("b.txt"), presentation: .pinned))
        #expect(documents.editorFocusRequest == nil)
        #expect(FileOpenRequest(path: path("a.txt"), presentation: .pinned).movesFocusToEditor == false)
    }

    /// クイックオープンから開くと、開いたタブへのフォーカスを求める。求めるたびに番号が進む
    @Test func openRequestsCanAskToFocusTheEditor() throws {
        let documents = OpenDocuments(content: FakeFileContents(), makeTextDocument: FakeTextDocumentFactory().make)
        documents.handleOpenRequest(FileOpenRequest(path: path("a.txt"), presentation: .pinned, movesFocusToEditor: true))
        let first = try #require(documents.editorFocusRequest)
        #expect(first.document === documents.selected)
        #expect(first.document.path == path("a.txt"))
        #expect(first.document.isPreview == false)

        // 開いているファイルをもう一度開いても求める（同じタブを選んでフォーカスを移す）
        documents.handleOpenRequest(FileOpenRequest(path: path("b.txt"), presentation: .preview))
        documents.handleOpenRequest(FileOpenRequest(path: path("a.txt"), presentation: .pinned, movesFocusToEditor: true))
        let second = try #require(documents.editorFocusRequest)
        #expect(second.document === first.document)
        #expect(second.serial == first.serial + 1)
        #expect(documents.documents.count == 2)
    }

    /// 行を指定して開くと、フォーカスと行を求める。行のない桁は渡さない（会話のファイルの参照。T65）
    @Test func openRequestsCanAskForALine() throws {
        let documents = OpenDocuments(content: FakeFileContents(), makeTextDocument: FakeTextDocumentFactory().make)
        documents.handleOpenRequest(FileOpenRequest(path: path("a.txt"), presentation: .preview, line: 12, column: 3))
        let request = try #require(documents.editorFocusRequest)
        #expect(request.document.path == path("a.txt"))
        #expect(request.document.isPreview)
        #expect(request.line == 12)
        #expect(request.column == 3)

        documents.handleOpenRequest(FileOpenRequest(path: path("b.txt"), presentation: .pinned, movesFocusToEditor: true, column: 3))
        let withoutLine = try #require(documents.editorFocusRequest)
        #expect(withoutLine.line == nil)
        #expect(withoutLine.column == nil)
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
