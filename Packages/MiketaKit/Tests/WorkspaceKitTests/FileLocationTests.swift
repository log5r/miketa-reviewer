import Foundation
import Testing
import WorkspaceKit

/// 会話の中のファイルの参照（AG-12、計画 3 の T65、M15）
struct FileLocationTests {
    let resolver = FileLocationResolver(rootURL: URL(filePath: "/Users/me/project", directoryHint: .isDirectory))

    func path(_ string: String) -> WorkspacePath {
        WorkspacePath(string)!
    }

    func found(_ text: String) -> [String] {
        let string = text as NSString
        return resolver.locations(in: text).map { match in
            let reference = match.location
            var description = "\(string.substring(with: match.range)) → \(reference.path)"
            if let line = reference.line { description += " L\(line)" }
            if let column = reference.column { description += " C\(column)" }
            return description
        }
    }

    // MARK: パスの変換

    @Test func pathsBecomeWorkspacePaths() {
        #expect(resolver.workspacePath(for: "src/a.swift") == path("src/a.swift"))
        #expect(resolver.workspacePath(for: "./src/a.swift") == path("src/a.swift"))
        #expect(resolver.workspacePath(for: "/Users/me/project/src/a.swift") == path("src/a.swift"))
        #expect(resolver.workspacePath(for: "src/../README.md") == path("README.md"))
        #expect(resolver.workspacePath(for: "src/果物.txt") == path("src/果物.txt"))
    }

    /// ワークスペースの外とルートそのものは参照にしない（M15）
    @Test func pathsOutsideTheWorkspaceAreRejected() {
        #expect(resolver.workspacePath(for: "/etc/hosts") == nil)
        #expect(resolver.workspacePath(for: "../other/a.swift") == nil)
        #expect(resolver.workspacePath(for: "/Users/me/project-old/a.swift") == nil)
        #expect(resolver.workspacePath(for: "/Users/me/project") == nil)
        #expect(resolver.workspacePath(for: "~/notes.txt") == nil)
        #expect(resolver.workspacePath(for: "") == nil)
    }

    /// ルートを指す絶対パス（ツリーのドラッグの元のワークスペースを確かめる。T66）
    @Test func rootIsRecognized() {
        #expect(resolver.isRoot("/Users/me/project"))
        #expect(resolver.isRoot("/Users/me/project/"))
        #expect(resolver.isRoot("/Users/me/project/src/.."))
        #expect(!resolver.isRoot("/Users/me/project/src"))
        #expect(!resolver.isRoot("/Users/me/project-old"))
        #expect(!resolver.isRoot("project"))
    }

    @Test func toolLocationsBecomeReferences() {
        #expect(resolver.location(path: "/Users/me/project/a.swift", line: 3) == FileLocation(path: path("a.swift"), line: 3))
        #expect(resolver.location(path: "a.swift", line: 0) == FileLocation(path: path("a.swift")))
        #expect(resolver.location(path: "/tmp/a.swift", line: 3) == nil)
    }

    // MARK: 本文の検出

    @Test func referencesWithLinesAndColumnsAreFound() {
        #expect(found("See src/a.swift:12 for details") == ["src/a.swift:12 → src/a.swift L12"])
        #expect(found("src/a.swift:12:5") == ["src/a.swift:12:5 → src/a.swift L12 C5"])
        #expect(found("(src/a.swift:12-20)") == ["src/a.swift:12-20 → src/a.swift L12"])
        #expect(found("src/a.swift#L7") == ["src/a.swift#L7 → src/a.swift L7"])
        #expect(found("Makefile:3") == ["Makefile:3 → Makefile L3"])
        #expect(found("/Users/me/project/b/c.py:4") == ["/Users/me/project/b/c.py:4 → b/c.py L4"])
    }

    @Test func referencesWithoutLinesAreFound() {
        #expect(found("Edited a.swift and docs/guide.md.") == ["a.swift → a.swift", "docs/guide.md → docs/guide.md"])
        #expect(found("Look at .github/workflows/ci.yml") == [".github/workflows/ci.yml → .github/workflows/ci.yml"])
        #expect(found("src/Makefile") == ["src/Makefile → src/Makefile"])
    }

    /// 拡張子も `/` も行もない語、URL、版、ワークスペースの外は参照にしない。
    /// `e.g.` のような語は候補になる（`a.h` と区別できない）。ファイルがあるかは使う側が確かめる
    @Test func nonReferencesAreIgnored() {
        #expect(found("README is fine, version 2.1.337") == [])
        #expect(found("e.g. this") == ["e.g → e.g"])
        #expect(found("https://example.com/a.html and mailto:x") == [])
        #expect(found("/etc/hosts:3 and ../up/a.swift") == [])
        #expect(found("--verbose -n 3") == [])
    }

    /// 範囲は UTF-16 で、日本語の後ろでも正しい
    @Test func rangesAreUTF16() throws {
        let text = "日本語の後に src/果物.txt:2 がある"
        let match = try #require(resolver.locations(in: text).first)
        #expect((text as NSString).substring(with: match.range) == "src/果物.txt:2")
        #expect(match.location == FileLocation(path: path("src/果物.txt"), line: 2))
    }

    // MARK: リンク

    @Test func linksRoundTrip() throws {
        let references = [
            FileLocation(path: path("a.swift")),
            FileLocation(path: path("src/果物 1.txt"), line: 4),
            FileLocation(path: path("b.swift"), line: 4, column: 2),
        ]
        for reference in references {
            let url = resolver.linkURL(for: reference)
            #expect(url.isFileURL)
            #expect(resolver.location(fromLink: url) == reference)
        }
    }

    @Test func markdownLinkDestinationsAreRead() throws {
        func link(_ string: String) -> FileLocation? {
            URL(string: string).flatMap(resolver.location(fromLink:))
        }
        #expect(link("src/a.swift") == FileLocation(path: path("src/a.swift")))
        #expect(link("src/a.swift#L12") == FileLocation(path: path("src/a.swift"), line: 12))
        #expect(link("src/a.swift#L12-L20") == FileLocation(path: path("src/a.swift"), line: 12))
        #expect(link("/Users/me/project/a.swift#L3C9") == FileLocation(path: path("a.swift"), line: 3, column: 9))
        #expect(link("file:///Users/me/project/a.swift") == FileLocation(path: path("a.swift")))
        #expect(link("https://example.com/a.swift") == nil)
        #expect(link("/etc/hosts") == nil)
        // ルートのファイルと行（Foundation は `main.swift` をスキームとみなす）
        #expect(link("main.swift:12") == FileLocation(path: path("main.swift"), line: 12))
        #expect(link("main.swift:12:3") == FileLocation(path: path("main.swift"), line: 12, column: 3))
        #expect(link("main.swift:12-20") == FileLocation(path: path("main.swift"), line: 12))
        #expect(link("tel:5551234") == nil)
        #expect(link("mailto:me@example.com") == nil)
        #expect(link("main.swift:abc") == nil)
    }
}
