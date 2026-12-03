/// ファイルツリーの 1 項目（設計 2.5）。
///
/// オブジェクトの同一性がそのまま項目の識別になる（`NSOutlineView` の項目に使う）。同じパスに同じ種類の項目が
/// ある間は同じオブジェクトのまま使い、種類が変わったり、消えて現れ直したりしたら別のオブジェクトになる。
/// 変化は `FileTree.revision` で知らせ、この型自体は観測の対象にしない（項目の数だけ観測の記録を持たないため）。
@MainActor
public final class FileTreeNode {
    /// 一覧で得た項目
    public internal(set) var entry: FileEntry
    /// 展開できるか。ディレクトリと、循環しないディレクトリへのリンク（設計 2.5）
    public let isExpandable: Bool
    /// 親。ルートでは nil
    public private(set) weak var parent: FileTreeNode?
    /// 展開しているか（読み込み中を含む）
    public internal(set) var isExpanded = false
    /// 読んだ子（並べ替え、絞り込み済み）。展開していないか、まだ読んでいなければ nil
    public internal(set) var children: [FileTreeNode]?
    /// 一覧を読んでいる最中か
    public internal(set) var isLoading = false
    /// 最後の一覧に失敗した理由。見せ方は UI が決める
    public internal(set) var loadError: WorkspaceError?

    /// 展開できるものの実体のパス（ワークスペースの外なら nil）。循環の判定に使う
    let realPath: WorkspacePath?
    /// ルートからここまでにたどったディレクトリへのリンクの数
    let linkDepth: Int

    // 差（`FileTreeSnapshot.difference(from:)`）に使う番号。どれも `FileTree.revision` の値
    /// 木に加えた番号
    let attachedRevision: UInt64
    /// 木から外した番号。外していなければ nil。一度外したものは戻さない
    var detachedRevision: UInt64?
    /// 同じオブジェクトのまま項目を更新した番号
    var entryRevision: UInt64
    /// 子の並びか、子の項目を最後に変えた番号
    var childrenRevision: UInt64

    // 読み込みの状態
    /// 読み込みの世代。読み始め、折りたたみ、外したときに進め、古い結果を捨てる
    var loadGeneration: UInt64 = 0
    /// 読み込み中に読み直しの要求が来た
    var needsReload = false
    /// 子の名前の並び（`children` と同じ順）。読み直しで前回の並びとして使う
    var childNames: [String] = []

    init(
        entry: FileEntry,
        parent: FileTreeNode?,
        isExpandable: Bool,
        realPath: WorkspacePath?,
        linkDepth: Int,
        revision: UInt64
    ) {
        self.entry = entry
        self.parent = parent
        self.isExpandable = isExpandable
        self.realPath = realPath
        self.linkDepth = linkDepth
        attachedRevision = revision
        entryRevision = revision
        childrenRevision = revision
    }

    /// ワークスペースのルートからの論理的なパス
    public var path: WorkspacePath { entry.path }

    /// 名前（パスの最後の要素）。ルートでは空
    public var name: String { entry.path.name }

    /// 木につながっているか
    var isAttached: Bool { detachedRevision == nil }

    /// ルートからの深さ（ルートは 0）
    var depth: Int { entry.path.components.count }
}
