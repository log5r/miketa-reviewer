import AgentKit
import Foundation
import Testing
import WorkspaceKit

/// 入力欄の `@` のメンション（AG-05、計画 3 の T66）
struct PromptMentionsTests {
    /// あるファイルとフォルダ（偽物）
    static let files: Set<String> = ["src/a.swift", "README.md", "My Docs/guide.md", "src/@types/index.d.ts", "docs/C#/guide.md", "notes/v1."]
    static let folders: Set<String> = ["src", "My Docs", "src/@types"]

    static func resolve(_ path: String) -> Bool? {
        if folders.contains(path) { return true }
        if files.contains(path) { return false }
        return nil
    }

    static func contents(_ text: String) -> [PromptContent] {
        PromptMentions.contents(of: text, resolve: resolve)
    }

    // MARK: 書き方

    @Test func mentionsAreWritten() {
        #expect(PromptMentions.mention(for: FileReference(path: "src/a.swift")) == "@src/a.swift")
        #expect(PromptMentions.mention(for: FileReference(path: "src/a.swift", lines: 3...3)) == "@src/a.swift#L3")
        #expect(PromptMentions.mention(for: FileReference(path: "src/a.swift", lines: 3...10)) == "@src/a.swift#L3-10")
        #expect(PromptMentions.mention(for: FileReference(path: "src", isDirectory: true)) == "@src/")
        #expect(PromptMentions.mention(for: FileReference(path: "My Docs/guide.md", lines: 2...4)) == ##"@"My Docs/guide.md"#L2-4"##)
        #expect(PromptMentions.completionText(path: "My Docs", isDirectory: true) == #""My Docs/""#)
        // 引用符のないメンションで区切りになる文字（`@`、`#`）と、末尾の句読点を含むパスも囲む
        #expect(PromptMentions.mention(for: FileReference(path: "src/@types/index.d.ts")) == #"@"src/@types/index.d.ts""#)
        #expect(PromptMentions.mention(for: FileReference(path: "docs/C#/guide.md", lines: 1...1)) == ##"@"docs/C#/guide.md"#L1"##)
        #expect(PromptMentions.completionText(path: "notes/v1.", isDirectory: false) == #""notes/v1.""#)
    }

    /// 書いたメンションを読むと、同じ参照に戻る
    @Test(arguments: [
        FileReference(path: "src/a.swift"),
        FileReference(path: "src/a.swift", lines: 7...7),
        FileReference(path: "src/a.swift", lines: 3...10),
        FileReference(path: "src", isDirectory: true),
        FileReference(path: "My Docs/guide.md", lines: 2...4),
        FileReference(path: "My Docs", isDirectory: true),
        FileReference(path: "src/@types/index.d.ts", lines: 4...5),
        FileReference(path: "src/@types", isDirectory: true),
        FileReference(path: "docs/C#/guide.md"),
        FileReference(path: "notes/v1."),
    ])
    func mentionsRoundTrip(reference: FileReference) {
        #expect(Self.contents(PromptMentions.mention(for: reference)) == [.reference(reference)])
    }

    // MARK: 送る内容への変換

    @Test func mentionsBecomeReferences() {
        #expect(Self.contents("@src/a.swift#L3-10 を直して、@README.md も見て") == [
            .reference(FileReference(path: "src/a.swift", lines: 3...10)),
            .text(" を直して、"),
            .reference(FileReference(path: "README.md")),
            .text(" も見て"),
        ])
    }

    /// 文末の句読点は含めない。ないファイル、メールアドレス、フォルダでないものに付けた `/` は文字のまま
    @Test func nonReferencesStayText() {
        #expect(Self.contents("Look at @README.md.") == [.text("Look at "), .reference(FileReference(path: "README.md")), .text(".")])
        #expect(Self.contents("@missing.swift と me@example.com") == [.text("@missing.swift と me@example.com")])
        #expect(Self.contents("@README.md/") == [.text("@README.md/")])
        #expect(Self.contents("plain text") == [.text("plain text")])
    }

    /// 本文が参照だけなら、空白だけの文字は送らない
    @Test func whitespaceOnlyTextIsDropped() {
        #expect(Self.contents("  @src/ \n") == [.reference(FileReference(path: "src", isDirectory: true))])
    }

    /// フォルダの行の範囲は捨てる
    @Test func foldersHaveNoLines() {
        #expect(Self.contents("@src#L3") == [.reference(FileReference(path: "src", isDirectory: true))])
    }

    /// 範囲は UTF-16
    @Test func matchRangesAreUTF16() throws {
        let text = "日本語 @src/a.swift#L2 です"
        let match = try #require(PromptMentions.matches(in: text).first)
        #expect((text as NSString).substring(with: match.range) == "@src/a.swift#L2")
        #expect(match.lines == 2...2)
    }

    // MARK: 補完

    @Test func partialMentionsAreFound() {
        func partial(_ text: String) -> String? {
            let location = (text as NSString).length
            return PromptMentions.partialMention(in: text, at: location).map { (text as NSString).substring(with: $0) }
        }
        #expect(partial("見て @") == "")
        #expect(partial("見て @src/a") == "src/a")
        #expect(partial("@Read") == "Read")
        #expect(partial("見て @src/a.swift ") == nil)
        #expect(partial("me@exam") == nil)
        #expect(partial(#"@"My Do"#) == nil)
        #expect(partial("@a.swift#L3") == nil)
        #expect(partial("no mention") == nil)
    }
}
