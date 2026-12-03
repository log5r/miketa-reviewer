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
        let id = WorkspaceID(normalizedPath: path)
        #expect(id.hexDigest == expected)
        #expect(id.normalizedPath == path)
    }

    @Test func normalizesThroughSymbolicLinks() throws {
        // macOS では /tmp は /private/tmp へのシンボリックリンク
        let viaLink = try WorkspaceID(folder: URL(filePath: "/tmp"))
        let direct = WorkspaceID(normalizedPath: "/private/tmp")
        #expect(viaLink == direct)
        #expect(viaLink.normalizedPath == "/private/tmp")
        #expect(viaLink.hexDigest.count == 64)
        #expect(viaLink.hexDigest.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test func throwsForMissingFolder() {
        let missing = URL(filePath: "/nonexistent-\(UUID().uuidString)")
        #expect(throws: WorkspaceError.pathResolutionFailed(errno: ENOENT)) {
            try WorkspaceID(folder: missing)
        }
    }

    // MARK: - 正規化（設計書 7.1）

    /// 一時ディレクトリの下に作った `Project` と、その正規化パス
    private func makeProject(in directory: StateTestDirectory) throws -> (url: URL, normalized: String) {
        let project = try directory.makeDirectory("Project")
        let normalized = try WorkspaceID.normalizedPath(of: project)
        // 一時ディレクトリは /var → /private/var のリンクの下にある
        #expect(normalized.hasPrefix("/private/"))
        #expect(!normalized.hasSuffix("/"))
        #expect(normalized.hasSuffix("/Project"))
        return (project, normalized)
    }

    @Test func symbolicLinkToFolderGivesSameID() throws {
        let directory = try StateTestDirectory()
        let (project, normalized) = try makeProject(in: directory)
        let link = directory.file("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)

        let id = try WorkspaceID(folder: link)

        #expect(id == WorkspaceID(normalizedPath: normalized))
        #expect(id.normalizedPath == normalized)
    }

    @Test func parentReferenceAndTrailingSlashGiveSameID() throws {
        let directory = try StateTestDirectory()
        let (_, normalized) = try makeProject(in: directory)
        _ = try directory.makeDirectory("Other")
        let base = directory.url.path(percentEncoded: false)
        let root = base.hasSuffix("/") ? String(base.dropLast()) : base

        let viaParent = try WorkspaceID(folder: URL(filePath: root + "/Other/../Project", directoryHint: .notDirectory))
        let withSlash = try WorkspaceID(folder: URL(filePath: root + "/Project/", directoryHint: .isDirectory))
        let withoutSlash = try WorkspaceID(folder: URL(filePath: root + "/Project", directoryHint: .notDirectory))

        #expect(viaParent.normalizedPath == normalized)
        #expect(withSlash.normalizedPath == normalized)
        #expect(withoutSlash.normalizedPath == normalized)
        #expect(Set([viaParent, withSlash, withoutSlash]).count == 1)
    }

    /// 大文字小文字を区別しないボリュームでは、`realpath(3)` が大文字小文字を実際の名前にそろえる（設計書 3.5、7.1。実機）。
    /// 大文字小文字だけが違うパスで開いても、同じ保存先になる。
    @Test func pathDifferingOnlyInCaseGivesSameIDOnCaseInsensitiveVolume() throws {
        let directory = try StateTestDirectory()
        let (_, normalized) = try makeProject(in: directory)
        let caseSensitive = try directory.url
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        try #require(caseSensitive == false, "The temporary directory is on a case-sensitive volume")

        let id = try WorkspaceID(folder: directory.url.appending(path: "PROJECT", directoryHint: .isDirectory))

        #expect(id.normalizedPath == normalized)
        #expect(id == WorkspaceID(normalizedPath: normalized))
    }

    @Test func differentFoldersGiveDifferentIDs() throws {
        let directory = try StateTestDirectory()
        let a = try WorkspaceID(folder: directory.makeDirectory("A"))
        let b = try WorkspaceID(folder: directory.makeDirectory("A/B"))
        #expect(a != b)
        #expect(a.hexDigest != b.hexDigest)
    }
}
