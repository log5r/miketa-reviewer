import Foundation
import Observation
import os

/// 遅延読み込みのファイルツリーのモデル（仕様 FT-01、FT-04、設計 2.5）。
///
/// 読むのはルートと、展開していて祖先もすべて展開しているディレクトリ（読み込み済みの階層）だけである。
/// 監視の変化（`apply(_:)`）は、読み込み済みの階層にだけ適用する。一覧と並べ替えはメインアクターの外で行い、
/// ここでは結果を項目に写すことだけをする。UI は `revision` を購読し、写し（`snapshot()`）の差を行の操作にする。
@MainActor
@Observable
public final class FileTree: WorkspaceChangeReceiving {
    /// ワークスペースのルート。常に展開している
    public let root: FileTreeNode
    /// 木の形か項目が変わるたびに増える
    public private(set) var revision: UInt64 = 0
    /// 展開状態（ルートを除く）。折りたたんだ階層の配下の展開状態も含む。保存の対象（WS-05、T08）
    public private(set) var expandedPaths: Set<WorkspacePath> = []

    /// たどるディレクトリへのリンクの数の上限（設計 2.5）
    static let maximumLinkDepth = 8

    @ObservationIgnored private let listing: any FileListing
    @ObservationIgnored private let filter: FileTreeFilter
    /// 読み込み済みの階層（ルートを含む）
    @ObservationIgnored private var loadedDirectories: [WorkspacePath: FileTreeNode] = [:]
    /// 読み込み中の Task。階層ごとに 1 つ
    @ObservationIgnored private var loadTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// `cancelLoading()` の後は読み込みを始めない
    @ObservationIgnored private var isStopped = false

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.fileTree")

    public init(listing: any FileListing, filter: FileTreeFilter = .default) {
        self.listing = listing
        self.filter = filter
        root = FileTreeNode(
            entry: FileEntry(path: .root, kind: .directory),
            parent: nil,
            isExpandable: true,
            realPath: .root,
            linkDepth: 0,
            revision: 0
        )
        root.isExpanded = true
        loadedDirectories[.root] = root
    }

    // MARK: - 読み込み

    /// ルートを読む。監視を始めてから呼ぶ（設計 3.5）
    public func loadRoot() {
        requestLoad(root)
    }

    /// 展開する。まだ読んでいなければ読み始める
    public func expand(_ node: FileTreeNode) {
        guard node !== root, node.isExpandable, node.isAttached else { return }
        expandedPaths.insert(node.path)
        guard !node.isExpanded else { return }
        open(node, revision: beginChange())
    }

    /// 折りたたむ。子と、配下の読み込み済みの階層を捨てる。配下の展開状態は覚えておく
    public func collapse(_ node: FileTreeNode) {
        guard node !== root, node.isAttached else { return }
        expandedPaths.remove(node.path)
        guard node.isExpanded else { return }
        close(node, revision: beginChange())
    }

    /// 展開状態を復元する（T08）。読み込み済みの階層の子にあるものから展開し、より深いものは親を読み終えたときに展開する。
    /// 存在しないものは、親を読んだ時点で除かれる
    public func restoreExpandedPaths(_ paths: some Sequence<WorkspacePath>) {
        let added = paths.filter { !$0.isRoot }
        expandedPaths.formUnion(added)
        openExistingNodes(at: added)
    }

    /// アプリ内の名前変更・移動（T14、T15）の結果で、元のパスと配下の展開状態を移動先へ付け替える。
    /// 木の形は変えず、移動先の項目が監視から届いたときに展開する（設計 2.5、3.4）
    public func relocateExpandedPaths(for move: PathMove) {
        var kept = Set<WorkspacePath>()
        var relocated: [WorkspacePath] = []
        for path in expandedPaths {
            if let destination = move.relocated(path) {
                relocated.append(destination)
            } else {
                kept.insert(path)
            }
        }
        guard !relocated.isEmpty else { return }
        expandedPaths = kept.union(relocated)
        openExistingNodes(at: relocated)
    }

    /// 読み込み済みの範囲にある項目。なければ nil
    public func node(at path: WorkspacePath) -> FileTreeNode? {
        if let directory = loadedDirectories[path] { return directory }
        guard let parentPath = path.parent, let parent = loadedDirectories[parentPath] else { return nil }
        return child(named: path.name, in: parent)
    }

    /// 読み込みをすべて止める。以後は読み込みを始めない（セッションの終了）
    public func cancelLoading() {
        isStopped = true
        for directory in loadedDirectories.values where loadTasks[ObjectIdentifier(directory)] != nil {
            cancelLoad(directory)
        }
    }

    /// 読み込みが落ち着くまで待つ（テスト用）。読み直しが続く間は待ち続ける
    public func waitForPendingLoads() async {
        while let task = loadTasks.values.first {
            await task.value
        }
    }

    // MARK: - 変化の適用

    public func workspaceDidChange(_ change: WorkspaceChange) {
        switch change {
        case .workTree(let changes): apply(changes)
        case .repository: break   // 受け手はフェーズ 2
        }
    }

    /// 作業ツリーの変化を、読み込み済みの階層に適用する（設計 2.5）。
    /// `.item` はその親を、`.subtree` はその親と、自身と配下の読み込み済みの階層を読み直す
    public func apply(_ changes: WorkspaceChangeSet) {
        var targets: [ObjectIdentifier: FileTreeNode] = [:]
        func add(_ path: WorkspacePath?) {
            guard let path, let directory = loadedDirectories[path] else { return }
            targets[ObjectIdentifier(directory)] = directory
        }
        for path in changes.items {
            add(path.parent)
        }
        for subtree in changes.subtrees {
            add(subtree.parent)
            for (path, directory) in loadedDirectories where path.isSelfOrDescendant(of: subtree) {
                targets[ObjectIdentifier(directory)] = directory
            }
        }
        for directory in targets.values.sorted(by: { $0.depth < $1.depth }) {
            requestLoad(directory)
        }
    }

    // MARK: - 写し

    /// 今の木の写し。UI はこれを前の写しと比べて行の操作にする（`FileTreeSnapshot.difference(from:)`）
    public func snapshot() -> FileTreeSnapshot {
        var directories: [ObjectIdentifier: FileTreeSnapshot.Directory] = [:]
        directories.reserveCapacity(loadedDirectories.count)
        for directory in loadedDirectories.values {
            directories[ObjectIdentifier(directory)] = FileTreeSnapshot.Directory(
                node: directory,
                parentID: directory.parent.map(ObjectIdentifier.init),
                children: directory.children ?? [],
                childrenRevision: directory.childrenRevision
            )
        }
        return FileTreeSnapshot(revision: revision, directories: directories)
    }

    // MARK: - 実装

    /// 変更の番号を進めて返す。1 回の操作で変えた項目には同じ番号を付ける
    private func beginChange() -> UInt64 {
        revision += 1
        return revision
    }

    /// 展開して読み始める。親は読み込み済みであること
    private func open(_ node: FileTreeNode, revision: UInt64) {
        node.isExpanded = true
        node.childrenRevision = revision
        loadedDirectories[node.path] = node
        requestLoad(node)
    }

    /// 折りたたむ。子を外し、配下の読み込み済みの階層も閉じる
    private func close(_ node: FileTreeNode, revision: UInt64) {
        cancelLoad(node)
        node.isExpanded = false
        if loadedDirectories[node.path] === node {
            loadedDirectories[node.path] = nil
        }
        for child in node.children ?? [] {
            detach(child, revision: revision)
        }
        node.children = nil
        node.childNames = []
        node.loadError = nil
        node.childrenRevision = revision
    }

    /// 木から外す。一度外したものは戻さない
    private func detach(_ node: FileTreeNode, revision: UInt64) {
        node.detachedRevision = revision
        if node.isExpanded {
            close(node, revision: revision)
        }
    }

    /// 既にある項目のうち、`paths` にあって展開していないものを展開する
    private func openExistingNodes(at paths: [WorkspacePath]) {
        var revision: UInt64?
        for path in paths.sorted(by: { $0.components.count < $1.components.count }) {
            guard let node = node(at: path), node !== root, node.isExpandable, !node.isExpanded else { continue }
            let current = revision ?? beginChange()
            revision = current
            open(node, revision: current)
        }
    }

    /// 並べた子の中から名前で探す（二分探索）
    private func child(named name: String, in directory: FileTreeNode) -> FileTreeNode? {
        guard let children = directory.children else { return nil }
        let names = directory.childNames
        // 並び（localizedStandardCompare）は正準等価な形（NFC と NFD）で位置が違う。一覧の名前の形が探す名前と違っても
        // 見つかるよう、そのまま、NFD、NFC の順に探す（ホストは NFD で作り、アプリが組み立てる名前は NFC のことが多い）
        var tried: [String] = []
        for candidate in [name, name.decomposedStringWithCanonicalMapping, name.precomposedStringWithCanonicalMapping]
        where !tried.contains(where: { $0.utf8.elementsEqual(candidate.utf8) }) {
            tried.append(candidate)
            if let index = Self.index(of: candidate, in: names) {
                return children[index]
            }
        }
        return nil
    }

    /// 並んだ `names` の中の `name` の添字（二分探索）
    private static func index(of name: String, in names: [String]) -> Int? {
        var low = 0
        var high = names.count
        while low < high {
            let middle = (low + high) / 2
            if FileTreeOrdering.areInIncreasingOrder(names[middle], name) {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low < names.count, names[low] == name else { return nil }
        return low
    }

    /// 読み直しを求める。読み込み中なら、終わった後にもう一度読む
    private func requestLoad(_ directory: FileTreeNode) {
        guard !isStopped, directory.isExpanded, directory.isAttached else { return }
        if loadTasks[ObjectIdentifier(directory)] != nil {
            directory.needsReload = true
            return
        }
        startLoad(directory)
    }

    private func startLoad(_ directory: FileTreeNode) {
        directory.loadGeneration &+= 1
        directory.needsReload = false
        directory.isLoading = true
        let generation = directory.loadGeneration
        let path = directory.path
        let previousNames = directory.childNames
        let listing = listing
        let filter = filter
        loadTasks[ObjectIdentifier(directory)] = Task { [weak self] in
            let outcome: Result<ArrangedEntries, any Error>
            do {
                outcome = .success(try await Self.list(path, listing: listing, filter: filter, previousNames: previousNames))
            } catch {
                outcome = .failure(error)
            }
            self?.finishLoad(directory, generation: generation, outcome: outcome)
        }
    }

    /// 一覧、絞り込み、並べ替え。メインアクターの外で動く
    @concurrent
    nonisolated static func list(
        _ path: WorkspacePath,
        listing: any FileListing,
        filter: FileTreeFilter,
        previousNames: [String]
    ) async throws -> ArrangedEntries {
        let entries = try await listing.contents(ofDirectory: path)
        try Task.checkCancellation()
        return try FileTreeOrdering.arrange(entries.filter(filter.includes), previousNames: previousNames)
    }

    private func cancelLoad(_ directory: FileTreeNode) {
        directory.loadGeneration &+= 1
        directory.needsReload = false
        directory.isLoading = false
        loadTasks.removeValue(forKey: ObjectIdentifier(directory))?.cancel()
    }

    private func finishLoad(_ directory: FileTreeNode, generation: UInt64, outcome: Result<ArrangedEntries, any Error>) {
        // 折りたたみ、外したこと、終了で世代が進んでいれば、古い結果として捨てる
        guard directory.loadGeneration == generation, directory.isAttached, directory.isExpanded else { return }
        loadTasks[ObjectIdentifier(directory)] = nil
        directory.isLoading = false
        switch outcome {
        case .success(let arranged):
            applyListing(arranged, to: directory, revision: beginChange())
        case .failure(is CancellationError):
            break
        case .failure(let error):
            // ホストは WorkspaceError か CancellationError だけを投げる（設計 9 章）。ほかは errno のない失敗にする
            let failure = error as? WorkspaceError ?? .fileSystemFailed(directory.path, errno: 0)
            Self.logger.error("一覧を読めなかった: \(directory.path.description), \(String(describing: failure))")
            applyListing(ArrangedEntries(entries: [], previousIndices: [], names: []), to: directory, revision: beginChange())
            directory.loadError = failure
        }
        if directory.needsReload, !isStopped {
            startLoad(directory)
        }
    }

    /// 読んだ一覧を子に写す。同じ名前で同じ種類の項目は同じオブジェクトのまま使う
    private func applyListing(_ arranged: ArrangedEntries, to directory: FileTreeNode, revision: UInt64) {
        let oldChildren = directory.children ?? []
        var reused = [Bool](repeating: false, count: oldChildren.count)
        var newChildren: [FileTreeNode] = []
        newChildren.reserveCapacity(arranged.entries.count)
        var toOpen: [FileTreeNode] = []
        var changed = directory.children == nil || directory.loadError != nil
        let hasExpandedPaths = !expandedPaths.isEmpty

        for (index, entry) in arranged.entries.enumerated() {
            if let previousIndex = arranged.previousIndices[index], previousIndex < oldChildren.count {
                let old = oldChildren[previousIndex]
                if old.entry.kind == entry.kind {
                    reused[previousIndex] = true
                    if old.entry != entry {
                        old.entry = entry
                        old.entryRevision = revision
                        changed = true
                    }
                    if hasExpandedPaths, old.isExpandable, !old.isExpanded, expandedPaths.contains(old.path) {
                        toOpen.append(old)
                    }
                    newChildren.append(old)
                    continue
                }
            }
            let node = makeNode(entry, parent: directory, revision: revision)
            changed = true
            if hasExpandedPaths, node.isExpandable, expandedPaths.contains(node.path) {
                toOpen.append(node)
            }
            newChildren.append(node)
        }
        for (index, old) in oldChildren.enumerated() where !reused[index] {
            detach(old, revision: revision)
            changed = true
        }

        directory.children = newChildren
        directory.childNames = arranged.names
        directory.loadError = nil
        if changed {
            directory.childrenRevision = revision
        }
        if hasExpandedPaths {
            pruneExpandedPaths(under: directory, children: newChildren)
        }
        for node in toOpen {
            open(node, revision: revision)
        }
    }

    /// `directory` の直下で展開できるものとして存在しない名前の展開状態を、配下も含めて除く
    private func pruneExpandedPaths(under directory: FileTreeNode, children: [FileTreeNode]) {
        let depth = directory.path.components.count
        let candidates = expandedPaths.filter { $0.isDescendant(of: directory.path) }
        guard !candidates.isEmpty else { return }
        let expandableNames = Set(children.lazy.filter(\.isExpandable).map(\.name))
        let stale = candidates.filter { !expandableNames.contains($0.components[depth]) }
        if !stale.isEmpty {
            expandedPaths.subtract(stale)
        }
    }

    /// 項目を作る。展開できるか（リンクの循環を含む）をここで決める（設計 2.5）
    private func makeNode(_ entry: FileEntry, parent: FileTreeNode, revision: UInt64) -> FileTreeNode {
        let isExpandable: Bool
        let realPath: WorkspacePath?
        var linkDepth = parent.linkDepth
        switch entry.kind {
        case .directory:
            isExpandable = true
            realPath = parent.realPath?.appending(entry.name)
        case .symbolicLink(let target) where target.kind == .directory:
            linkDepth += 1
            realPath = target.pathInWorkspace
            isExpandable = linkDepth <= Self.maximumLinkDepth && !Self.isCyclicLink(to: target.pathInWorkspace, from: parent)
        default:
            isExpandable = false
            realPath = nil
        }
        return FileTreeNode(
            entry: entry,
            parent: parent,
            isExpandable: isExpandable,
            realPath: realPath,
            linkDepth: linkDepth,
            revision: revision
        )
    }

    /// `parent` に置かれたリンクが、自分を含むディレクトリかその祖先、または論理的なパスの祖先の実体を指すか。
    /// リンク先がワークスペースの外なら判定できない（リンクの数の上限で止める）
    static func isCyclicLink(to target: WorkspacePath?, from parent: FileTreeNode) -> Bool {
        guard let target else { return false }
        if let parentReal = parent.realPath, parentReal.isSelfOrDescendant(of: target) {
            return true
        }
        var ancestor: FileTreeNode? = parent
        while let current = ancestor {
            if current.realPath == target { return true }
            ancestor = current.parent
        }
        return false
    }
}
