import Foundation
import Testing
import WorkspaceKit

@MainActor
struct WorkspaceSessionTests {
    @Test func keepsRootURLAsGiven() {
        let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
        let session = WorkspaceSession(rootURL: root)
        #expect(session.rootURL == root)
    }
}
