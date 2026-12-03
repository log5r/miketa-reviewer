import Foundation

/// ファイルツリーの写し（設計 2.5）。読み込み済みの階層ごとに、その時点の子の並びを持つ。
///
/// UI（T08）は最後に反映した写しを持ち、`NSOutlineView` のデータソースはそこから答える。モデルが変わったら新しい写しを取り、
/// `difference(from:)` を行の操作にする。子の配列はモデルと共有するので、写しは読み込み済みの階層の数だけの費用で取れる。
@MainActor
public struct FileTreeSnapshot {
    struct Directory {
        let node: FileTreeNode
        let parentID: ObjectIdentifier?
        let children: [FileTreeNode]
        let childrenRevision: UInt64
    }

    /// 写しを取ったときの `FileTree.revision`
    public let revision: UInt64
    let directories: [ObjectIdentifier: Directory]

    init(revision: UInt64, directories: [ObjectIdentifier: Directory]) {
        self.revision = revision
        self.directories = directories
    }

    /// 写しの時点の子。展開していないか、読み込み前なら空
    public func children(of node: FileTreeNode) -> [FileTreeNode] {
        directories[ObjectIdentifier(node)]?.children ?? []
    }

    /// 写しの時点で展開していたか（読み込み中を含む）
    public func isExpanded(_ node: FileTreeNode) -> Bool {
        directories[ObjectIdentifier(node)] != nil
    }

    /// `older` からこの写しまでの差。`older` は同じ木の、より前の写しであること
    public func difference(from older: FileTreeSnapshot) -> FileTreeDifference {
        var childChanges: [FileTreeDifference.ChildChanges] = []
        var removedIDs = Set<ObjectIdentifier>()

        for (id, directory) in directories {
            guard let previous = older.directories[id],
                  previous.childrenRevision != directory.childrenRevision
            else { continue }
            var removed = IndexSet()
            for (index, child) in previous.children.enumerated() {
                if let detached = child.detachedRevision, detached > older.revision, detached <= revision {
                    removed.insert(index)
                    if child.isExpandable { removedIDs.insert(ObjectIdentifier(child)) }
                }
            }
            var inserted = IndexSet()
            var updated = IndexSet()
            for (index, child) in directory.children.enumerated() {
                if child.attachedRevision > older.revision {
                    inserted.insert(index)
                } else if child.entryRevision > older.revision {
                    updated.insert(index)
                }
            }
            if !removed.isEmpty || !inserted.isEmpty || !updated.isEmpty {
                childChanges.append(.init(parent: directory.node, removed: removed, inserted: inserted, updated: updated))
            }
        }

        // 前は展開していて今はしていないもの。親が残っていて、自分が消えていなければ折りたたむ
        var collapsed: [FileTreeNode] = []
        for (id, previous) in older.directories where directories[id] == nil {
            guard let parentID = previous.parentID, directories[parentID] != nil, !removedIDs.contains(id) else { continue }
            collapsed.append(previous.node)
        }
        // 今は展開していて前はしていなかったもの。親が先
        var expanded: [FileTreeNode] = []
        for (id, directory) in directories where older.directories[id] == nil {
            expanded.append(directory.node)
        }

        return FileTreeDifference(
            collapsed: collapsed.sorted(by: Self.deeperFirst),
            childChanges: childChanges.sorted { Self.shallowerFirst($0.parent, $1.parent) },
            expanded: expanded.sorted(by: Self.shallowerFirst)
        )
    }

    private static func shallowerFirst(_ lhs: FileTreeNode, _ rhs: FileTreeNode) -> Bool {
        if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
        return lhs.path.description < rhs.path.description
    }

    private static func deeperFirst(_ lhs: FileTreeNode, _ rhs: FileTreeNode) -> Bool {
        if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
        return lhs.path.description < rhs.path.description
    }
}

/// 2 つの写しの差（設計 2.5）。`NSOutlineView` の操作に、次の順で写す。
///
/// 1. `collapsed` を `collapseItem`
/// 2. `childChanges` を親ごとに `removeItems`（前の写しの添字）、`insertItems`（後の写しの添字）、`reloadItem`
/// 3. `expanded` を `expandItem`（親が先）
///
/// 並び順は名前だけで決まるので、移動は現れない。消えた階層の配下は親の削除に含まれ、個別には出ない。
@MainActor
public struct FileTreeDifference {
    /// 1 つの親の子の変化
    public struct ChildChanges {
        public let parent: FileTreeNode
        /// 前の写しの子の添字
        public let removed: IndexSet
        /// 後の写しの子の添字
        public let inserted: IndexSet
        /// 同じ項目のまま内容が変わったもの。後の写しの子の添字
        public let updated: IndexSet
    }

    /// 折りたたむ項目（深いものが先）
    public let collapsed: [FileTreeNode]
    /// 親ごとの子の変化（浅い親が先）
    public let childChanges: [ChildChanges]
    /// 展開する項目（親が先）。`childChanges` の挿入の後に展開する
    public let expanded: [FileTreeNode]

    public var isEmpty: Bool { collapsed.isEmpty && childChanges.isEmpty && expanded.isEmpty }
}
