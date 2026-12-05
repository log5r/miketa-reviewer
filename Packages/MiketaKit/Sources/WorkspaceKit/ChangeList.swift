import DiffCore
import GitKit

/// 「変更」ナビゲータのグループ（設計 2.3。仕様 GIT-01）。並びは表示の順
public enum ChangeGroup: Sendable, Hashable, CaseIterable {
    /// 競合。解決（エディタで直してステージ）が要るので先頭に置く
    case conflicted
    /// ステージ済み（インデックス対 HEAD）
    case staged
    /// 未ステージ（作業ツリー対インデックス）
    case unstaged
    /// 未追跡
    case untracked
}

/// 「変更」ナビゲータの 1 行の変化の種類（状態の文字と、読み上げの文言に使う）
public enum ChangeItemKind: Sendable, Hashable {
    case modified
    case typeChanged
    case added
    case deleted
    case renamed
    case copied
    case untracked
    case conflict(ConflictKind)
}

/// 「変更」ナビゲータの 1 行（設計 2.3）
public struct ChangeItem: Sendable, Hashable, Identifiable {
    public struct ID: Sendable, Hashable {
        public var group: ChangeGroup
        public var path: RepoPath
    }

    public var group: ChangeGroup
    /// リポジトリのパス（名前変更とコピーでは先）
    public var path: RepoPath
    /// 名前変更とコピーの元
    public var originalPath: RepoPath?
    public var kind: ChangeItemKind
    /// ワークスペースのパス。ワークスペースの外（サブフォルダを開いたとき）と UTF-8 でないパスは nil
    public var workspacePath: WorkspacePath?

    public var id: ID { ID(group: group, path: path) }

    /// 差分のタブで開くときの指す先（T55）。ワークスペースの中ならワークスペースのパス、外ならリポジトリのパス。
    /// UTF-8 として読めないパス（ワークスペースのパスにも保存の形にもできない）は nil で、差分を開けない
    public var diffLocation: DiffTabLocation? {
        if let workspacePath { return .workspace(workspacePath) }
        return path.isValidUTF8 ? .outsideWorkspace(path) : nil
    }

    public init(group: ChangeGroup, path: RepoPath, originalPath: RepoPath? = nil, kind: ChangeItemKind, workspacePath: WorkspacePath?) {
        self.group = group
        self.path = path
        self.originalPath = originalPath
        self.kind = kind
        self.workspacePath = workspacePath
    }
}

/// 「変更」ナビゲータの一覧（設計 2.3。仕様 GIT-01、GIT-02、GIT-03）。
///
/// 状態の項目をグループに振り分ける。ステージ済みと未ステージの両方の変化があるファイルは、両方のグループに出る。
/// 無視したファイルは出さない。グループの中はパスのバイト列の順
public struct ChangeList: Sendable, Hashable {
    /// 空でないグループだけを、`ChangeGroup` の順に持つ
    public private(set) var groups: [Group]

    public struct Group: Sendable, Hashable {
        public var group: ChangeGroup
        public var items: [ChangeItem]
    }

    public var isEmpty: Bool { groups.isEmpty }

    public init(status: RepositoryStatus, mapping: RepositoryPathMapping) {
        var byGroup: [ChangeGroup: [ChangeItem]] = [:]
        func add(_ group: ChangeGroup, _ path: RepoPath, _ kind: ChangeItemKind, original: RepoPath? = nil) {
            byGroup[group, default: []].append(ChangeItem(
                group: group, path: path, originalPath: original, kind: kind, workspacePath: mapping.workspacePath(for: path)
            ))
        }
        for entry in status.entries {
            switch entry {
            case .tracked(let change):
                if let staged = change.staged {
                    add(.staged, change.path, Self.kind(staged), original: Self.isRenameOrCopy(staged) ? change.originalPath : nil)
                }
                if let unstaged = change.unstaged {
                    add(.unstaged, change.path, Self.kind(unstaged), original: Self.isRenameOrCopy(unstaged) ? change.originalPath : nil)
                }
            case .conflict(let conflict):
                add(.conflicted, conflict.path, .conflict(conflict.kind))
            case .untracked(let path):
                add(.untracked, path, .untracked)
            case .ignored:
                continue
            }
        }
        groups = ChangeGroup.allCases.compactMap { group in
            guard let items = byGroup[group], !items.isEmpty else { return nil }
            return Group(group: group, items: items.sorted { $0.path < $1.path })
        }
    }

    private static func kind(_ kind: ChangeKind) -> ChangeItemKind {
        switch kind {
        case .modified: .modified
        case .typeChanged: .typeChanged
        case .added: .added
        case .deleted: .deleted
        case .renamed: .renamed
        case .copied: .copied
        // 競合は `.conflict` の項目で来る。追跡中の変化に unmerged は来ないが、来たら変更として扱う
        case .unmerged: .modified
        }
    }

    private static func isRenameOrCopy(_ kind: ChangeKind) -> Bool {
        kind == .renamed || kind == .copied
    }
}

/// 「変更」ナビゲータのファイル単位の操作（設計 2.3。仕様 GIT-02、GIT-03）
public enum ChangeAction: Sendable, Hashable, CaseIterable {
    case stage
    case unstage
    /// 変更の破棄（確認つき）。未ステージと未追跡だけ（仕様 GIT-03。計画 2 の H1）
    case discard

    /// この操作の対象になる項目。選んだ項目のうち、操作できるものだけを返す（空なら操作は無効）。
    ///
    /// - ステージ: 未ステージ、未追跡、競合（解決済みとして印を付ける）
    /// - アンステージ: ステージ済み
    /// - 破棄: 未ステージと未追跡。ステージ済みの変更は戻さないので、ステージ済みは対象にしない。
    ///   競合はインデックスに戻す内容がないので対象にしない
    public func targets(in selection: [ChangeItem]) -> [ChangeItem] {
        selection.filter { item in
            switch self {
            case .stage: item.group != .staged
            case .unstage: item.group == .staged
            case .discard: item.group == .unstaged || item.group == .untracked
            }
        }
    }

    /// 選んだ項目に対して有効か
    public func isAvailable(for selection: [ChangeItem]) -> Bool {
        !targets(in: selection).isEmpty
    }

    /// ステージ・アンステージに渡すパス。名前変更の元も含める（元の削除は名前変更の一部なので、アンステージで残らないように）。
    /// コピーの元は含めない（元は変わっておらず、元にある別の変更までステージ・アンステージしてしまう）。重複は除く
    public static func paths(of items: [ChangeItem]) -> [RepoPath] {
        var seen = Set<RepoPath>()
        var paths: [RepoPath] = []
        for item in items {
            let original = item.kind == .renamed ? item.originalPath : nil
            for path in [original, item.path].compactMap(\.self) where seen.insert(path).inserted {
                paths.append(path)
            }
        }
        return paths
    }

    /// 破棄の項目。未追跡はゴミ箱へ、未ステージはインデックスの内容へ戻す。同じパスは 1 つにする
    public static func discardItems(of items: [ChangeItem]) -> [DiscardItem] {
        var seen = Set<RepoPath>()
        var result: [DiscardItem] = []
        for item in ChangeAction.discard.targets(in: items) where seen.insert(item.path).inserted {
            result.append(item.group == .untracked ? .untrackedFile(item.path) : .trackedFile(item.path))
        }
        return result
    }
}

// MARK: - 次・前のファイル（T45。仕様 DF-06。設計 8.2 の「移動、選択、コピー、検索」）

extension ChangeList {
    /// 差分を開ける項目を、ナビゲータの並び（グループ、項目の順）で。ワークスペースの外の項目も含め（T55）、
    /// UTF-8 でないパスの項目（`diffLocation` が nil）は除く
    public var navigableItems: [ChangeItem] {
        groups.flatMap(\.items).filter { $0.diffLocation != nil }
    }

    /// 今の差分の次・前の項目。
    ///
    /// 今の項目は、パスが同じで比較対象がグループの既定（`DiffComparison.default(for:)`）のもの、なければパスが同じ最初のもの。
    /// どちらもなければ、次は先頭、前は末尾の項目。端の先は nil
    public func item(adjacentTo location: DiffTabLocation?, comparison: DiffComparison?, direction: DiffNavigationDirection) -> ChangeItem? {
        let items = navigableItems
        let current = items.firstIndex { $0.diffLocation == location && DiffComparison.default(for: $0.group) == comparison }
            ?? items.firstIndex { $0.diffLocation == location }
        guard let current else {
            return direction == .next ? items.first : items.last
        }
        let target = direction == .next ? current + 1 : current - 1
        return items.indices.contains(target) ? items[target] : nil
    }
}
