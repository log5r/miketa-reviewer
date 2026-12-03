/// 作業ツリーのスナップショット（設計書 5.4。仕様 RV-01、NFR-07）。
///
/// フェーズ 2 は破棄の前の記録（`pre-discard`）だけを作る。比較、復元、掃除と、ほかの種類はフェーズ 3 で足す。
public protocol SnapshotStore: Sendable {
    /// 作業ツリー全体（未追跡ファイルを含む）をスナップショットとして記録する。
    ///
    /// ユーザーのインデックス、HEAD、ブランチ、スタッシュには触れない。フックは動かさない。
    func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot
}

/// スナップショットの種類。参照の名前の末尾とコミットメッセージに書く
public enum SnapshotKind: String, Sendable, Hashable {
    /// 変更の破棄の前（GIT-03、DF-15）
    case preDiscard = "pre-discard"
}

/// スナップショットの属する範囲。参照の名前の 1 段に当たる
public enum SnapshotScope: Sendable, Hashable {
    /// エージェントのセッションに属さないもの
    case local

    /// 参照の名前の要素
    public var component: String {
        switch self {
        case .local: "local"
        }
    }
}

/// 記録したスナップショット
public struct Snapshot: Sendable, Hashable {
    /// 隠し参照の名前（`refs/miketa/<wt-id>/<scope>/<連番>-<種類>`）
    public var refName: String
    public var commit: ObjectID
    public var kind: SnapshotKind
    public var scope: SnapshotScope
    /// 記録から除いた未追跡ファイル
    public var excluded: [SnapshotExclusion]

    public init(refName: String, commit: ObjectID, kind: SnapshotKind, scope: SnapshotScope, excluded: [SnapshotExclusion]) {
        self.refName = refName
        self.commit = commit
        self.kind = kind
        self.scope = scope
        self.excluded = excluded
    }
}

/// 記録から除いた未追跡ファイル
public struct SnapshotExclusion: Sendable, Hashable {
    public enum Reason: Sendable, Hashable {
        /// サイズの上限を超えた
        case tooLarge(size: Int64)
        /// ネストしたリポジトリ（git は gitlink として記録し、中にコミットがないと失敗する）
        case nestedRepository
    }

    public var path: RepoPath
    public var reason: Reason

    public init(path: RepoPath, reason: Reason) {
        self.path = path
        self.reason = reason
    }
}
