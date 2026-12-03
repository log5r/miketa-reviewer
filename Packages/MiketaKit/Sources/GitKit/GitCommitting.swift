/// コミットと、進行中の操作の続行・中止・スキップ（設計書 5.1。仕様 GIT-04、GIT-09）
public protocol GitCommitting: Sendable {
    /// インデックスの内容をコミットする。フックは動かし、署名は git の設定に従う。
    ///
    /// マージ中ならマージコミットになる（マージの続行。計画 2 の K12）。
    /// - Returns: 作ったコミット
    func commit(_ request: CommitRequest) async throws -> ObjectID

    /// HEAD のコミットのメッセージ（amend の入力欄に入れる）。HEAD がなければ nil
    func headCommitMessage() async throws -> String?

    /// マージのメッセージ（`MERGE_MSG` から `#` で始まる行を除いたもの）。マージ中でなければ nil
    func mergeMessage() async throws -> String?

    /// 進行中の操作を続行・中止・スキップする。
    ///
    /// - Returns: 操作が終わったら `.finished`。次のコミットで競合したなどで続いていれば `.stopped`
    /// - Throws: `operation.supportedActions` にない組み合わせは、git を呼ばずに `GitOperationError.unsupported`。
    ///   解決していない競合が残っているなど、進めなかったときは `GitError.commandFailed`
    func control(_ operation: InProgressOperation, _ action: OperationAction) async throws -> OperationOutcome
}

/// コミットの指定
public struct CommitRequest: Sendable, Hashable {
    /// 件名と本文。そのまま git に渡す
    public var message: String
    /// HEAD のコミットを置き換える
    public var amend: Bool
    /// `Signed-off-by` の trailer を足す
    public var signOff: Bool

    public init(message: String, amend: Bool = false, signOff: Bool = false) {
        self.message = message
        self.amend = amend
        self.signOff = signOff
    }
}

/// 進行中の操作への指示（仕様 GIT-09）
public enum OperationAction: Sendable, Hashable, CaseIterable {
    case `continue`
    case abort
    case skip
}

/// 続行・中止・スキップの後の状態
public enum OperationOutcome: Sendable, Hashable {
    /// 操作が終わった
    case finished
    /// 操作が続いている（次のコミットで競合した、リベースの `edit` で止まったなど）
    case stopped
}

public enum GitOperationError: Error, Sendable, Hashable {
    /// その操作では使えない指示
    case unsupported(InProgressOperation, OperationAction)
}

extension InProgressOperation {
    /// 使える指示。マージは中止だけ（続行はコミットの入力欄から行う。計画 2 の K12）
    public var supportedActions: Set<OperationAction> {
        switch self {
        case .merge: [.abort]
        case .rebase, .cherryPick, .revert: [.continue, .abort, .skip]
        }
    }
}
