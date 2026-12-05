import DiffCore
import Foundation
import Observation

// レビューコメント（T71。設計 2.5 の「レビューコメント」。仕様 RV-02、DF-16。計画 3 の M13、N9）

/// コメントの識別子。ウィンドウの中で 1 から振る
public struct ReviewCommentID: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static func < (lhs: ReviewCommentID, rhs: ReviewCommentID) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String { String(rawValue) }
}

/// コメントを付けた比較
public enum ReviewCommentSource: Sendable, Hashable {
    /// Git の差分のタブ
    case diff(DiffTabLocation, DiffComparison)
    /// ディスクとの比較（T51）
    case diskComparison(WorkspacePath)
    /// ターンの差分（T70）
    case turnChange(TurnChangeTarget, DiffTabLocation)

    /// 指すファイル
    public var location: DiffTabLocation {
        switch self {
        case .diff(let location, _), .turnChange(_, let location): location
        case .diskComparison(let path): .workspace(path)
        }
    }

    /// 差分のタブの比較。コメントを付けられないタブ（編集の提案）は nil
    @MainActor
    public static func of(_ document: OpenDocument) -> ReviewCommentSource? {
        switch document.kind {
        case .diff:
            guard let location = document.diffLocation, let comparison = document.diff?.comparison else { return nil }
            return .diff(location, comparison)
        case .diskComparison:
            return .diskComparison(document.path)
        case .turnChange:
            guard let target = document.turnChange else { return nil }
            let location: DiffTabLocation = document.outsideWorkspacePath.map(DiffTabLocation.outsideWorkspace) ?? .workspace(document.path)
            return .turnChange(target, location)
        case .file, .proposal:
            return nil
        }
    }
}

/// レビューコメントの下書き
public struct ReviewComment: Sendable, Hashable, Identifiable {
    public let id: ReviewCommentID
    public var source: ReviewCommentSource
    /// 旧側か新側か
    public var side: DiffSide
    /// その側の行（0 始まり）
    public var lines: ClosedRange<Int>
    /// 付けたときのその行の本文（改行を含まない）
    public var excerpt: [String]
    public var body: String
    public var createdAt: Date

    public init(
        id: ReviewCommentID, source: ReviewCommentSource, side: DiffSide, lines: ClosedRange<Int>,
        excerpt: [String], body: String, createdAt: Date
    ) {
        self.id = id
        self.source = source
        self.side = side
        self.lines = lines
        self.excerpt = excerpt
        self.body = body
        self.createdAt = createdAt
    }
}

/// レビューコメントの下書き。メモリの上だけに持ち、ウィンドウを閉じると消える（RV-02 の P0。永続化は RV-08）
@MainActor
@Observable
public final class ReviewComments {
    /// 作った順
    public private(set) var drafts: [ReviewComment] = []
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private let now: @MainActor () -> Date

    public init(now: @escaping @MainActor () -> Date = { Date() }) {
        self.now = now
    }

    /// 下書きを足す。本文が空白だけなら足さずに nil
    @discardableResult
    public func add(
        source: ReviewCommentSource, side: DiffSide, lines: ClosedRange<Int>, excerpt: [String], body: String
    ) -> ReviewComment? {
        guard !Self.isBlank(body) else { return nil }
        let comment = ReviewComment(
            id: ReviewCommentID(rawValue: nextID), source: source, side: side, lines: lines, excerpt: excerpt, body: body, createdAt: now()
        )
        nextID += 1
        drafts.append(comment)
        return comment
    }

    /// 本文を置き換える。空白だけなら置き換えずに偽。ないコメントも偽
    @discardableResult
    public func update(_ id: ReviewCommentID, body: String) -> Bool {
        guard !Self.isBlank(body), let index = drafts.firstIndex(where: { $0.id == id }) else { return false }
        drafts[index].body = body
        return true
    }

    public func remove(_ id: ReviewCommentID) {
        drafts.removeAll { $0.id == id }
    }

    public func comment(_ id: ReviewCommentID) -> ReviewComment? {
        drafts.first { $0.id == id }
    }

    /// 比較 `source` に付けたコメント。作った順
    public func drafts(for source: ReviewCommentSource) -> [ReviewComment] {
        drafts.filter { $0.source == source }
    }

    static func isBlank(_ body: String) -> Bool {
        body.allSatisfy(\.isWhitespace)
    }
}
