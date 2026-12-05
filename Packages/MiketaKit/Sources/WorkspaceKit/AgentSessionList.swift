import AgentKit
import Foundation

// セッションの一覧（T69。設計 2.5 の「一覧」「開く」。仕様 AG-10、WS-05、計画 3 の M11）

/// セッションの一覧の項目
public struct AgentSessionListItem: Sendable, Hashable, Identifiable {
    public var reference: AgentSessionReference
    /// 題名（最初の発言の 1 行目）。分からなければ nil
    public var title: String?
    /// 最後に更新した日時。分からなければ nil
    public var updatedAt: Date?
    public var origin: Origin

    public enum Origin: Sendable, Hashable {
        /// アプリの索引にある（アプリが始めたか、アプリで開いた）
        case app
        /// プロバイダの外部の一覧だけにある（ターミナルなどで作られた）。過去の会話は出さない（M11）
        case external
    }

    public init(reference: AgentSessionReference, title: String?, updatedAt: Date?, origin: Origin) {
        self.reference = reference
        self.title = title
        self.updatedAt = updatedAt
        self.origin = origin
    }

    public var id: AgentSessionReference { reference }
}

public enum AgentSessionList {
    /// 索引 `index` と外部の一覧 `external` を併せる。同じセッションは 1 つにまとめ、作成元は `app`、題名は索引のもの
    /// （なければ外部のもの）、更新日時は新しいほうにする。外部の題名は索引と同じ規則で 1 行にして切る。
    /// 並びは更新日時の新しい順（日時がないものは最後。同じなら ID の順）
    public static func merge(index: [AgentSessionRecord], external: [AgentSessionSummary]) -> [AgentSessionListItem] {
        var items: [AgentSessionReference: AgentSessionListItem] = [:]
        for record in index {
            items[record.reference] = AgentSessionListItem(
                reference: record.reference, title: record.title, updatedAt: record.updatedAt, origin: .app
            )
        }
        for summary in external {
            let reference = AgentSessionReference(provider: summary.provider, id: summary.id)
            let title = summary.title.flatMap { AgentSessionRecord.title(from: [.text($0)]) }
            if var item = items[reference] {
                if item.title == nil { item.title = title }
                if let date = summary.updatedAt, date > (item.updatedAt ?? .distantPast) { item.updatedAt = date }
                items[reference] = item
            } else {
                items[reference] = AgentSessionListItem(reference: reference, title: title, updatedAt: summary.updatedAt, origin: .external)
            }
        }
        return items.values.sorted { lhs, rhs in
            switch (lhs.updatedAt, rhs.updatedAt) {
            case (let left?, let right?) where left != right: left > right
            case (.some, nil): true
            case (nil, .some): false
            default: lhs.reference.id.rawValue < rhs.reference.id.rawValue
            }
        }
    }
}
