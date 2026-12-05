import DiffCore
import Foundation
import GitKit
import Testing
@testable import WorkspaceKit

/// レビューコメントの送信のプロンプト（設計 2.5 の「プロンプトの形」。RV-02。T72）
@MainActor
struct ReviewPromptTests {
    static let a = WorkspacePath("Sources/a.swift")!
    static let b = WorkspacePath("README.md")!

    private static func comment(
        _ id: Int, _ source: ReviewCommentSource, side: DiffSide = .new, lines: ClosedRange<Int>, excerpt: [String], body: String
    ) -> ReviewComment {
        ReviewComment(
            id: ReviewCommentID(rawValue: id), source: source, side: side, lines: lines, excerpt: excerpt, body: body,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// ファイルごとにまとめ、ファイルの順は最初のコメントの順、ファイルの中は渡した順
    @Test func commentsAreGroupedByFile() {
        let comments = [
            Self.comment(1, .diff(.workspace(Self.a), .workingTreeToIndex), lines: 11...13, excerpt: ["let a = 1", "let b = 2", "let c = 3"], body: "Rename these."),
            Self.comment(2, .editor(Self.b), lines: 0...0, excerpt: ["# Title"], body: "  Use sentence case.\n"),
            Self.comment(3, .editor(Self.a), lines: 40...40, excerpt: ["return x"], body: "Why?"),
        ]
        let text = ReviewPrompt.text(for: comments, workspacePrefix: [])
        #expect(text == """
        Please address the following review comments.

        ## `Sources/a.swift:12-14`

        ```
        let a = 1
        let b = 2
        let c = 3
        ```

        Rename these.

        ## `Sources/a.swift:41`

        ```
        return x
        ```

        Why?

        ## `README.md:1`

        ```
        # Title
        ```

        Use sentence case.

        """)
    }

    /// 旧側の行には語を添える。文言は渡したものを使う
    @Test func oldSideLinesAreMarked() {
        let labels = ReviewPrompt.Labels(introduction: "次のレビューコメントに対応してください。", oldSide: "（変更前）")
        let text = ReviewPrompt.text(
            for: [Self.comment(1, .diff(.workspace(Self.a), .indexToHead), side: .old, lines: 4...4, excerpt: ["old()"], body: "戻して")],
            workspacePrefix: [], labels: labels
        )
        #expect(text.hasPrefix("次のレビューコメントに対応してください。\n\n## `Sources/a.swift:5` （変更前）\n"))
        #expect(text.hasSuffix("戻して\n"))
    }

    /// 抜粋の行末の CR を除き、フェンスは抜粋の中のバッククォートの並びより長くする。抜粋がなければ省く
    @Test func excerptsAreFencedSafely() {
        let crlf = Self.comment(1, .editor(Self.a), lines: 0...1, excerpt: ["a\r", "b\r"], body: "x")
        #expect(ReviewPrompt.section(for: crlf, path: "a", labels: .english) == "## `a:1-2`\n\n```\na\nb\n```\n\nx")
        let fenced = Self.comment(2, .editor(Self.b), lines: 2...2, excerpt: ["````swift"], body: "y")
        #expect(ReviewPrompt.section(for: fenced, path: "b", labels: .english) == "## `b:3`\n\n`````\n````swift\n`````\n\ny")
        let empty = Self.comment(3, .editor(Self.b), lines: 99...99, excerpt: [], body: "z")
        #expect(ReviewPrompt.section(for: empty, path: "b", labels: .english) == "## `b:100`\n\nz")
    }

    /// ワークスペースの外のファイルは、ワークスペースの根からリポジトリの根までさかのぼる
    @Test func outsidePathsClimbToTheRepositoryRoot() {
        #expect(ReviewPrompt.path(of: .workspace(Self.a), workspacePrefix: ["app"]) == "Sources/a.swift")
        #expect(ReviewPrompt.path(of: .outsideWorkspace(RepoPath("lib/b.swift")), workspacePrefix: ["app", "ios"]) == "../../lib/b.swift")
        #expect(ReviewPrompt.path(of: .outsideWorkspace(RepoPath("lib/b.swift")), workspacePrefix: []) == "lib/b.swift")
    }

    /// 送った下書きをまとめて消す。送っている間に足した下書きは残る
    @Test func sentDraftsAreRemoved() throws {
        let comments = ReviewComments()
        let first = try #require(comments.add(source: .editor(Self.a), side: .new, lines: 0...0, excerpt: [], body: "1"))
        let second = try #require(comments.add(source: .editor(Self.a), side: .new, lines: 1...1, excerpt: [], body: "2"))
        let sent = Set(comments.drafts.map(\.id))
        let third = try #require(comments.add(source: .editor(Self.b), side: .new, lines: 0...0, excerpt: [], body: "3"))
        comments.remove(sent)
        #expect(comments.drafts.map(\.id) == [third.id])
        #expect(!comments.drafts.contains { $0.id == first.id || $0.id == second.id })
        #expect(ReviewCommentSource.editor(Self.a).location == .workspace(Self.a))
    }
}
