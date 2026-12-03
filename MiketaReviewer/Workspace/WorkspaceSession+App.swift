import Foundation
import WorkspaceKit

extension WorkspaceSession {
    /// アプリのセッション。開いた文書のバッファは textStorage（`TextStorageBuffer`）にする（設計 2.5、8.1）
    convenience init(rootURL: URL, host: any WorkspaceHost, trust: WorkspaceTrustBinding? = nil) {
        self.init(rootURL: rootURL, host: host, trust: trust, makeTextDocument: TextStorageBuffer.makeDocument(decoded:diskFingerprint:))
    }
}
