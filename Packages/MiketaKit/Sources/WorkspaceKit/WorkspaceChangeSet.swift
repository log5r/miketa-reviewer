/// まとめた作業ツリーの変化（設計 3.5）。
///
/// 重複を除いた形を保つ。同じパスは 1 つにし、`.subtree` はそのパスと配下の `.item` と `.subtree` を吸収する。
public struct WorkspaceChangeSet: Sendable, Equatable {
    /// そのパスだけを見直すもの。どれも `subtrees` のどれかの配下ではない
    public private(set) var items: Set<WorkspacePath> = []
    /// そのパスと配下を見直すもの。互いに配下の関係にない
    public private(set) var subtrees: Set<WorkspacePath> = []

    public init() {}

    public init(_ events: some Sequence<FileSystemEvent>) {
        for event in events { insert(event) }
    }

    public var isEmpty: Bool { items.isEmpty && subtrees.isEmpty }

    public mutating func insert(_ event: FileSystemEvent) {
        let path = event.path
        if isCoveredBySubtree(path) { return }
        switch event.scope {
        case .item:
            items.insert(path)
        case .subtree:
            items = items.filter { !$0.isSelfOrDescendant(of: path) }
            subtrees = subtrees.filter { !$0.isDescendant(of: path) }
            subtrees.insert(path)
        }
    }

    public mutating func formUnion(_ other: WorkspaceChangeSet) {
        for path in other.subtrees { insert(FileSystemEvent(path: path, scope: .subtree)) }
        for path in other.items { insert(FileSystemEvent(path: path, scope: .item)) }
    }

    /// `path` 自身か祖先にかかる変化の範囲。なければ nil
    public func scope(affecting path: WorkspacePath) -> ChangeScope? {
        if isCoveredBySubtree(path) { return .subtree }
        if items.contains(path) { return .item }
        return nil
    }

    private func isCoveredBySubtree(_ path: WorkspacePath) -> Bool {
        guard !subtrees.isEmpty else { return false }
        return path.selfAndAncestors.contains { subtrees.contains($0) }
    }
}

/// `FileChangeFeed` が流す変化
public enum WorkspaceChange: Sendable, Equatable {
    case workTree(WorkspaceChangeSet)
    /// ルート直下の `.git` 内の変化（受け手はフェーズ 2）
    case repository
}
