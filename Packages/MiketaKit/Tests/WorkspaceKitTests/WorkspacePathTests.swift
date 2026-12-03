import Foundation
import Testing
import WorkspaceKit

struct WorkspacePathTests {
    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    @Test func parsesRelativePaths() {
        #expect(WorkspacePath("") == .root)
        #expect(WorkspacePath.root.isRoot)
        #expect(path("a/b/c.txt").components == ["a", "b", "c.txt"])
        #expect(path("a/b/c.txt").description == "a/b/c.txt")
        #expect(path(".gitignore").components == [".gitignore"])
    }

    @Test(arguments: ["/a", "a/", "a//b", "./a", "a/../b", "..", ".", "a/\0b"])
    func rejectsInvalidPaths(_ string: String) {
        #expect(WorkspacePath(string) == nil)
    }

    @Test func navigatesParentsAndChildren() {
        let file = path("dir/sub/file.swift")
        #expect(file.name == "file.swift")
        #expect(file.parent == path("dir/sub"))
        #expect(path("dir").parent == .root)
        #expect(WorkspacePath.root.parent == nil)
        #expect(WorkspacePath.root.name == "")
        #expect(path("dir").appending("sub") == path("dir/sub"))
        #expect(file.selfAndAncestors == [.root, path("dir"), path("dir/sub"), file])
    }

    @Test func comparesDescendantsByComponent() {
        #expect(path("dir/a").isDescendant(of: path("dir")))
        #expect(path("dir/a/b").isDescendant(of: path("dir")))
        #expect(path("dir").isDescendant(of: .root))
        #expect(!path("dir").isDescendant(of: path("dir")))
        #expect(path("dir").isSelfOrDescendant(of: path("dir")))
        // 文字列の前方一致ではなく、要素単位で比べる
        #expect(!path("dirx/a").isDescendant(of: path("dir")))
    }

    @Test func treatsNFCAndNFDAsEqual() {
        let nfc = path("フォルダ/\u{304C}.txt")
        let nfd = path("フォルダ/\u{304B}\u{3099}.txt")
        #expect(nfc == nfd)
        #expect(Set([nfc]).contains(nfd))
        #expect(nfd.isDescendant(of: path("フォルダ")))
    }

    @Test func distinguishesCase() {
        #expect(path("Readme.md") != path("README.md"))
    }

    @Test func roundTripsThroughCodableAsString() throws {
        let original = [path("a/b.txt"), .root]
        let data = try JSONEncoder().encode(original)
        #expect(String(decoding: data, as: UTF8.self) == #"["a\/b.txt",""]"#)
        #expect(try JSONDecoder().decode([WorkspacePath].self, from: data) == original)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([WorkspacePath].self, from: Data(#"["../x"]"#.utf8))
        }
    }

    @Test func relocatesMovedPaths() {
        let move = PathMove(source: path("dir"), destination: path("other/renamed"))
        #expect(move.relocated(path("dir")) == path("other/renamed"))
        #expect(move.relocated(path("dir/a/b.txt")) == path("other/renamed/a/b.txt"))
        #expect(move.relocated(path("dirx/a.txt")) == nil)
        #expect(move.relocated(path("elsewhere.txt")) == nil)

        // 大文字小文字だけの名前変更
        let caseOnly = PathMove(source: path("readme.md"), destination: path("README.md"))
        #expect(caseOnly.relocated(path("readme.md")) == path("README.md"))
    }
}
