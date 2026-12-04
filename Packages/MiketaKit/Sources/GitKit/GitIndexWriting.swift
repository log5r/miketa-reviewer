import DiffCore

/// インデックスへの書き込み（設計書 5.1、5.3。仕様 GIT-02、DF-15）。破棄（`discard`）は T36 で足す
public protocol GitIndexWriting: Sendable {
    /// ファイル単位のステージ。新規、変更、削除、モードの変化、バイナリを含む。空なら何もしない
    func stage(_ paths: [RepoPath]) async throws
    /// ファイル単位のアンステージ。最初のコミットの前は、インデックスから項目を外す。空なら何もしない
    func unstage(_ paths: [RepoPath]) async throws
    /// 選択単位（ハンク、行）のステージ・アンステージを許すか（設計書 5.3）
    func lineEditingSupport(for path: RepoPath) async throws -> LineEditingSupport
    /// 選択単位のステージ・アンステージ（blob 方式。設計書 5.3）。
    ///
    /// - Parameter expected: 内容を計算したときのインデックスの項目の oid。nil はインデックスに中身がない
    ///   （項目がない、intent-to-add の項目）ことを表す
    /// - Throws: `GitIndexError.indexChanged`（照合で食い違った。書かない）、`.lineEditingUnsupported`
    func writeIndexEntry(_ entry: IndexEdit.Result, path: RepoPath, expected: ObjectID?) async throws
    /// インデックスの項目が計算したときのままかを照合する（書かない。T46 の選択単位の破棄が使う）。
    ///
    /// - Parameter expected: `writeIndexEntry(_:path:expected:)` と同じ規則の oid
    /// - Throws: `GitIndexError.indexChanged`（食い違った）
    func checkIndexEntry(_ path: RepoPath, expected: ObjectID?) async throws

    /// 追跡中のファイルの作業ツリーを、インデックスの内容へ戻す（設計書 5.3 の手順 6。T36）。
    ///
    /// git の変換（改行コード、`working-tree-encoding`）を通して書く。未追跡のファイルと選択単位の破棄は扱わない
    /// （呼び出し側がホストで行う。設計書 2.5）。スナップショットの記録は呼び出し側が先に行う
    func discard(_ paths: [RepoPath]) async throws
}

/// 選択単位の操作を許すか（設計書 5.3）
public enum LineEditingSupport: Sendable, Hashable {
    case supported
    case unsupported(LineEditingLimitation)
}

/// 選択単位の操作を許さない理由（設計書 5.3、計画 2 の D6）
public enum LineEditingLimitation: Sendable, Hashable {
    /// filter 属性がある（LFS、git-crypt など）。値はドライバの名前
    case filter(String)
    /// サブモジュール
    case submodule
    /// シンボリックリンク
    case symbolicLink
    /// 競合中
    case conflict
    /// パスが UTF-8 でない
    case pathNotUTF8
    /// 差分の両側で改行の単位が違う（UTF-8 などと UTF-16 の間でエンコーディングが変わった）。
    /// git でなく、選択単位の入口が差分から判定する（T46）
    case encodingChanged
}

/// インデックスへの書き込みのエラー（設計書 5.3）
public enum GitIndexError: Error, Sendable, Hashable {
    /// 書く直前の照合で、インデックスの項目が計算したときと違った。差分を計算し直す
    case indexChanged(RepoPath)
    /// 選択単位の操作を許さないパス
    case lineEditingUnsupported(RepoPath, LineEditingLimitation)
}
