import DiffCore
import GitKit

/// 差分のタブで選んだ変更（ハンクか行）に対する操作（T46。設計 2.5、8.2。仕様 DF-15、GIT-03）
public enum DiffLineOperation: Sendable, Hashable, CaseIterable {
    case stage
    case unstage
    case discard

    /// 比較対象で使える操作。作業ツリー対インデックスではステージと破棄、インデックス対 HEAD ではアンステージ。
    /// 作業ツリー対 HEAD はインデックスとの差を表さないので、どれも使えない
    public static func available(in comparison: DiffComparison) -> [DiffLineOperation] {
        switch comparison {
        case .workingTreeToIndex: [.stage, .discard]
        case .indexToHead: [.unstage]
        case .workingTreeToHead: []
        }
    }
}

/// 差分を計算したときの前提（T46。設計 2.5 の「差分のタブ」）。選んだ変更の操作に使う
public struct DiffEditBasis: Sendable, Hashable {
    /// 書くパス（名前変更なら新しいパス）
    public var path: RepoPath
    /// 計算した比較対象。切り替えた直後の古い内容で、新しい比較対象の操作をしないために持つ
    public var comparison: DiffComparison
    /// 計算したときの状態の項目のインデックスの oid（照合に使う）。nil はインデックスに中身がない
    public var indexID: ObjectID?
    /// 旧側の内容があったか（空のファイルと、ないことを分ける）
    public var oldExists: Bool
    /// 新側の内容があったか
    public var newExists: Bool
    /// 未追跡のファイル
    public var isUntracked: Bool
    /// ワークスペースの外のファイル（T55）。作業ツリーのファイルをホストで書けないので、破棄を使えない
    public var isOutsideWorkspace: Bool

    public init(
        path: RepoPath, comparison: DiffComparison, indexID: ObjectID?, oldExists: Bool, newExists: Bool, isUntracked: Bool,
        isOutsideWorkspace: Bool = false
    ) {
        self.path = path
        self.comparison = comparison
        self.indexID = indexID
        self.oldExists = oldExists
        self.newExists = newExists
        self.isUntracked = isUntracked
        self.isOutsideWorkspace = isOutsideWorkspace
    }

    /// この差分で使える操作。ワークスペースの外のファイルでは破棄を除く（T55。ファイル単位の破棄と同じく、外は書けない）
    public var operations: [DiffLineOperation] {
        let available = DiffLineOperation.available(in: comparison)
        return isOutsideWorkspace ? available.filter { $0 != .discard } : available
    }

    /// 状態の項目から前提を作る。競合、無視、項目がない（状態に出ないファイル）なら nil
    static func make(entry: StatusEntry?, comparison: DiffComparison, oldExists: Bool, newExists: Bool) -> DiffEditBasis? {
        switch entry {
        case .tracked(let change):
            DiffEditBasis(
                path: change.path, comparison: comparison, indexID: change.indexID.isZero ? nil : change.indexID,
                oldExists: oldExists, newExists: newExists, isUntracked: false
            )
        case .untracked(let path):
            DiffEditBasis(path: path, comparison: comparison, indexID: nil, oldExists: oldExists, newExists: newExists, isUntracked: true)
        case .conflict, .ignored, nil:
            nil
        }
    }
}

extension IndexEdit.Selection {
    /// 変更の行だけに絞った選択
    func restricted(to changes: [LineChange]) -> IndexEdit.Selection {
        var result = IndexEdit.Selection()
        for change in changes {
            result.old.formUnion(old.intersection(change.old))
            result.new.formUnion(new.intersection(change.new))
        }
        return result
    }

    /// 変更のすべての行を選んでいるか
    func covers(_ changes: [LineChange]) -> Bool {
        changes.allSatisfy { change in change.old.allSatisfy(old.contains) && change.new.allSatisfy(new.contains) }
    }

    var isEmpty: Bool {
        old.isEmpty && new.isEmpty
    }
}

extension RepositoryModel {
    /// 差分で選んだ変更をステージ・アンステージ・破棄する（T46。設計 2.5 の選択単位の入口）。
    ///
    /// 選択が変更のすべてで、片側の内容がない（ファイルの追加か削除）ときは、ファイル単位の操作にする（blob 方式では、
    /// 削除の代わりに空のファイルが残るため）。それ以外は blob 方式で書く。破棄は記録してから書く（`discard(_:)`）。
    /// 破棄は、インデックスの項目と作業ツリーのファイルが計算したときのままかを確かめてから書く。
    ///
    /// - Parameters:
    ///   - diff: 差分のタブが計算した差分
    ///   - basis: その差分を計算したときの前提
    ///   - order: 変更の一部の行だけを選んだときの並び。設定（SET-05）は T52 で足す
    /// - Returns: 破棄で記録したスナップショット。ステージとアンステージ、選択が空のときは nil
    /// - Throws: `RepositoryError.notAvailable`（信頼済みで開けていない、比較対象で使えない操作）、
    ///   `GitIndexError.indexChanged`、`.lineEditingUnsupported`（両側のエンコーディングの改行の単位が違えば `.encodingChanged`）、
    ///   `RepositoryError.workingTreeChanged`、git とホストの失敗
    @discardableResult
    public func apply(
        _ operation: DiffLineOperation,
        to diff: FileDiff,
        basis: DiffEditBasis,
        selection: IndexEdit.Selection,
        order: IndexEdit.LineOrder = .paired
    ) async throws -> Snapshot? {
        guard basis.operations.contains(operation) else { throw RepositoryError.notAvailable }
        let changes = diff.lines.changes
        let selection = selection.restricted(to: changes)
        guard !selection.isEmpty else { return nil }
        let path = basis.path
        let wholeFile = selection.covers(changes)

        // 破棄は計算したときのインデックスの内容へ戻すので、確認の間にインデックスが変わっていたら断る
        if operation == .discard {
            try await checkIndexEntry(path, expected: basis.indexID)
        }

        switch operation {
        case .stage where wholeFile && !basis.newExists:
            try await stage([path])
            return nil
        case .unstage where wholeFile && (!basis.oldExists || !basis.newExists):
            try await unstage([path])
            return nil
        case .discard where wholeFile && basis.isUntracked:
            return try await discard([.untrackedFile(path, expected: diff.new.bytes)])
        default:
            break
        }

        // `IndexEdit` は両側の改行の単位が同じことを前提とする（UTF-8 などと UTF-16 の間で変わったものは断る）
        guard diff.old.unit == diff.new.unit else {
            throw GitIndexError.lineEditingUnsupported(path, .encodingChanged)
        }
        if case .unsupported(let limitation) = try await lineEditingSupport(for: path) {
            throw GitIndexError.lineEditingUnsupported(path, limitation)
        }
        switch operation {
        case .stage:
            try await writeIndexEntry(IndexEdit.stage(diff, selection: selection, order: order), path: path, expected: basis.indexID)
            return nil
        case .unstage:
            try await writeIndexEntry(IndexEdit.unstage(diff, selection: selection, order: order), path: path, expected: basis.indexID)
            return nil
        case .discard:
            return try await discard([.lines(path: path, diff: diff, selection: selection, order: order)])
        }
    }
}
