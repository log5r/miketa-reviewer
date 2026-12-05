/// 作業ツリーのスナップショット（設計書 5.4。仕様 RV-01、NFR-07）。
///
/// フェーズ 2 は破棄の前の記録（`pre-discard`）を作った。フェーズ 3 で、ターンの種類と中止の前の記録（`pre-reset`）、
/// 比較、一覧を足した。復元と掃除は、それを使う RV-06、RV-13 とともにフェーズ 4 で足す（計画 3 の M2）。
public protocol SnapshotStore: Sendable {
    /// 作業ツリー全体（未追跡ファイルを含む）をスナップショットとして記録する。
    ///
    /// ユーザーのインデックス、HEAD、ブランチ、スタッシュには触れない。フックは動かさない。
    func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot

    /// 2 つのスナップショットのツリー同士の変更（名前変更を検出する）。ユーザーのインデックスと HEAD は通さない
    func changes(from start: Snapshot, to end: Snapshot) async throws -> [TreeChange]

    /// このワークツリーの、範囲に属するスナップショットを参照から読み直す。連番の順
    func list(scope: SnapshotScope) async throws -> [Snapshot]
}

/// スナップショットの種類。参照の名前の末尾とコミットメッセージに書く
public enum SnapshotKind: String, Sendable, Hashable, CaseIterable {
    /// エージェントのターンの開始時（RV-01）
    case turnStart = "turn-start"
    /// エージェントのターンの終了時（RV-01）
    case turnEnd = "turn-end"
    /// 変更の破棄の前（GIT-03、DF-15）
    case preDiscard = "pre-discard"
    /// 進行中の操作の中止（`merge --abort` など）の前（RV-01。計画 3 の M5）
    case preReset = "pre-reset"
}

/// スナップショットの属する範囲。参照の名前の 1 段に当たる
public enum SnapshotScope: Sendable, Hashable {
    /// エージェントのセッションに属さないもの
    case local
    /// エージェントのセッション。値はセッションの ID（`GitKit` は `AgentKit` に依存しないので文字列で持つ）
    case session(String)

    /// 参照の名前の要素
    public var component: String {
        switch self {
        case .local: "local"
        case .session(let id): id
        }
    }

    /// 参照の名前の要素から作る。`local` 以外はセッションとみなす
    public init(component: String) {
        self = component == "local" ? .local : .session(component)
    }

    /// 参照の名前の 1 段に使えるか。英数字と `-`、`_`、`.` だけで、`.` で始まらず、`local` でないセッションの ID
    public var isValid: Bool {
        switch self {
        case .local:
            return true
        case .session(let id):
            guard !id.isEmpty, id != "local", !id.hasPrefix("."), !id.hasSuffix(".lock"), !id.contains("..") else { return false }
            return id.utf8.allSatisfy { byte in
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".")
            }
        }
    }
}

/// スナップショットの操作の失敗
public enum SnapshotError: Error, Sendable, Hashable {
    /// 範囲の ID が参照の名前に使えない
    case invalidScope(SnapshotScope)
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
    /// 記録したときの HEAD（スナップショットのコミットの親）。最初のコミットの前なら nil。
    /// ターンの開始時と終了時で違えば、ターンの間に HEAD が変わった（設計書 6.4）
    public var head: ObjectID?

    public init(
        refName: String,
        commit: ObjectID,
        kind: SnapshotKind,
        scope: SnapshotScope,
        excluded: [SnapshotExclusion],
        head: ObjectID? = nil
    ) {
        self.refName = refName
        self.commit = commit
        self.kind = kind
        self.scope = scope
        self.excluded = excluded
        self.head = head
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
