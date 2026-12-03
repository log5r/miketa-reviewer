import Foundation
import Testing
import WorkspaceKit

struct WorkspaceIDTests {
    @Test(arguments: [
        ("/Users/example/Project", "15fe9b99d653417f54264809d3681d1cd1df1f1ca1bcaaab9c8dab2d8aea5200"),
        ("/Users/example/プロジェクト", "0f684102e4730f05202dcb93d9b61c643b0b93071215dc6e65c4a40244727cbf"),
    ])
    func hashesUTF8BytesOfNormalizedPath(path: String, expected: String) {
        // 期待値は `printf '%s' <path> | shasum -a 256` で求めたもの
        #expect(WorkspaceID(normalizedPath: path).hexDigest == expected)
    }

    @Test func normalizesThroughSymbolicLinks() throws {
        // macOS では /tmp は /private/tmp へのシンボリックリンク
        let viaLink = try WorkspaceID(folder: URL(filePath: "/tmp"))
        let direct = WorkspaceID(normalizedPath: "/private/tmp")
        #expect(viaLink == direct)
        #expect(viaLink.hexDigest.count == 64)
        #expect(viaLink.hexDigest.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test func throwsForMissingFolder() {
        let missing = URL(filePath: "/nonexistent-\(UUID().uuidString)")
        #expect(throws: WorkspaceError.pathResolutionFailed(errno: ENOENT)) {
            try WorkspaceID(folder: missing)
        }
    }
}
