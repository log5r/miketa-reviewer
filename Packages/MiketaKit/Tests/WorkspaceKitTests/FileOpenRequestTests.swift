import Foundation
import Testing
import WorkspaceKit

/// 受け取った要求を記録する受け手
@MainActor
private final class RecordingOpenHandler: FileOpenRequestHandling {
    private(set) var requests: [FileOpenRequest] = []

    func handleOpenRequest(_ request: FileOpenRequest) {
        requests.append(request)
    }
}

/// ファイルを開く要求の接続点（設計 2.5、T08）。
@MainActor
struct FileOpenRequestTests {
    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)

    private func makeSession() -> WorkspaceSession {
        WorkspaceSession(rootURL: root, host: FakeWorkspaceHost(), clock: ManualClock(), makeTextDocument: FakeTextDocumentFactory().make)
    }

    private static let file = WorkspacePath("Sources/main.swift")!

    @Test func requestsAreHandedToTheHandlerInOrder() {
        let session = makeSession()
        let handler = RecordingOpenHandler()
        session.fileOpenHandler = handler

        session.requestOpen(FileOpenRequest(path: Self.file, presentation: .preview))
        session.requestOpen(FileOpenRequest(path: Self.file, presentation: .pinned))

        #expect(handler.requests == [
            FileOpenRequest(path: Self.file, presentation: .preview),
            FileOpenRequest(path: Self.file, presentation: .pinned),
        ])
    }

    /// 受け手がいない間は、要求を捨てる。後から設定した受け手には、前の要求は届かない。
    @Test func requestsWithoutHandlerAreDropped() {
        let session = makeSession()
        session.fileOpenHandler = nil
        session.requestOpen(FileOpenRequest(path: Self.file, presentation: .preview))

        let handler = RecordingOpenHandler()
        session.fileOpenHandler = handler
        #expect(handler.requests.isEmpty)
    }

    /// 受け手は弱く持つ。受け手がセッションを持っても循環しない。
    @Test func handlerIsHeldWeakly() {
        let session = makeSession()
        var handler: RecordingOpenHandler? = RecordingOpenHandler()
        session.fileOpenHandler = handler
        weak let weakHandler = handler

        handler = nil

        #expect(weakHandler == nil)
        #expect(session.fileOpenHandler == nil)
        // 受け手が消えた後の要求は捨てられる
        session.requestOpen(FileOpenRequest(path: Self.file, presentation: .pinned))
    }
}
