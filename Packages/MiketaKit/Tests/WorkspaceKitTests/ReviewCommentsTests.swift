import DiffCore
import Foundation
import GitKit
import Testing
@testable import WorkspaceKit

/// レビューコメントの下書き（設計 2.5 の「レビューコメント」。RV-02、DF-16。T71）
@MainActor
struct ReviewCommentsTests {
    static let date = Date(timeIntervalSince1970: 1_000)
    static let path = WorkspacePath("Sources/a.swift")!
    static let source = ReviewCommentSource.diff(.workspace(path), .workingTreeToIndex)

    @Test func addingUpdatingAndRemoving() throws {
        let comments = ReviewComments(now: { Self.date })
        let first = try #require(comments.add(source: Self.source, side: .new, lines: 2...4, excerpt: ["a", "b", "c"], body: "直して"))
        let second = try #require(comments.add(source: .diskComparison(Self.path), side: .old, lines: 0...0, excerpt: ["x"], body: "これは?"))
        #expect(first.id == ReviewCommentID(rawValue: 1))
        #expect(second.id == ReviewCommentID(rawValue: 2))
        #expect(first.createdAt == Self.date)
        #expect(comments.drafts.map(\.id) == [first.id, second.id])
        #expect(comments.drafts(for: Self.source).map(\.id) == [first.id])

        #expect(comments.update(first.id, body: "名前を変えて"))
        #expect(comments.comment(first.id)?.body == "名前を変えて")
        #expect(comments.comment(first.id)?.excerpt == ["a", "b", "c"])

        comments.remove(first.id)
        #expect(comments.drafts.map(\.id) == [second.id])
        #expect(!comments.update(first.id, body: "x"))
        // 消した後も識別子は使い回さない
        #expect(comments.add(source: Self.source, side: .new, lines: 1...1, excerpt: [], body: "次")?.id == ReviewCommentID(rawValue: 3))
    }

    /// 本文が空白だけのコメントは作らず、直しても空にしない
    @Test func blankBodiesAreRejected() throws {
        let comments = ReviewComments()
        #expect(comments.add(source: Self.source, side: .new, lines: 0...0, excerpt: [], body: " \n\t") == nil)
        #expect(comments.drafts.isEmpty)
        let comment = try #require(comments.add(source: Self.source, side: .new, lines: 0...0, excerpt: [], body: "x"))
        #expect(!comments.update(comment.id, body: "\n"))
        #expect(comments.comment(comment.id)?.body == "x")
    }

    /// 差分のタブの比較。編集の提案とエディタのタブには付けない
    @Test func sourcesFollowTheDocument() {
        let documents = OpenDocuments(content: FakeFileContents(), makeTextDocument: FakeTextDocumentFactory().make)
        let diff = documents.openDiff(.workspace(Self.path), comparison: .indexToHead, presentation: .pinned)
        #expect(ReviewCommentSource.of(diff) == .diff(.workspace(Self.path), .indexToHead))
        let outside = documents.openDiff(.outsideWorkspace(RepoPath("../b.swift")), comparison: .workingTreeToHead, presentation: .pinned)
        #expect(ReviewCommentSource.of(outside) == .diff(.outsideWorkspace(RepoPath("../b.swift")), .workingTreeToHead))
        #expect(ReviewCommentSource.of(outside)?.location == .outsideWorkspace(RepoPath("../b.swift")))
        #expect(ReviewCommentSource.diskComparison(Self.path).location == .workspace(Self.path))
    }
}
