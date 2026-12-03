import Darwin
import Foundation
import LocalHost
import Testing
import WorkspaceKit

/// ファイル名の索引を実際のファイルシステムで作る（設計 2.5、3.5。仕様 NAV-01）。
///
/// 索引の走査は `LocalWorkspaceHost.walk` の性質（リンクをたどらない、指定した名前のディレクトリに入らない）に頼る。
/// 循環するリンクと、ワークスペースの外を指すリンクがあっても、走査が終わり、リンクの先が索引に入らないことを確かめる。
@MainActor
struct FileNameIndexLocalTests {
    @Test func indexesRealFilesWithoutFollowingDirectoryLinks() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory("src")
        dir.makeDirectory("src/node_modules")
        dir.makeDirectory(".git")
        dir.makeDirectory(".github")
        dir.write("src/main.swift")
        dir.write("src/node_modules/dep.js")
        dir.write(".git/HEAD")
        dir.write(".github/ci.yml")
        dir.write(".env")
        dir.write("\u{304B}\u{3099}.txt")             // が（NFD）
        symlink("src/main.swift", dir.path + "/main-link.swift")
        symlink(".", dir.path + "/loop")              // 自分自身を指す（循環）
        symlink("src", dir.path + "/src-link")        // ワークスペース内のディレクトリ
        symlink("/usr/bin", dir.path + "/outside")    // ワークスペースの外
        let host = try dir.makeHost()

        let index = FileNameIndex(listing: host)
        index.build()
        await index.waitUntilSettled()

        #expect(index.state == .ready)
        #expect(Set(index.snapshot.allPaths.map(\.description)) == [
            "src/main.swift", ".github/ci.yml", ".env", "\u{304B}\u{3099}.txt", "main-link.swift",
        ])
        // NFC で入力しても見つかり、開くパスは保存された形（NFD）
        let match = try #require(try await index.search("\u{304C}").first)
        #expect(match.path.description.unicodeScalars.elementsEqual("\u{304B}\u{3099}.txt".unicodeScalars))
    }
}
