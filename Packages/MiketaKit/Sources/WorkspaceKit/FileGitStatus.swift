import GitKit

/// ファイルツリーの行に出す Git の状態（T41。設計 2.5。仕様 FT-03）。
///
/// HEAD に対する作業ツリーの状態で、ステージしたかどうかは区別しない（「変更」ナビゲータで示す）
public enum FileGitStatus: Sendable, Hashable, CaseIterable {
    case modified
    case added
    case deleted
    case renamed
    case copied
    case untracked
    case conflicted
    case ignored
}

/// ワークスペースのパスから Git の状態を引く表（T41。設計 2.5）。`RepositoryState` から作る
public struct FileGitStatusMap: Sendable, Equatable {
    /// ファイル（とディレクトリ自身）の状態
    private var statuses: [WorkspacePath: FileGitStatus] = [:]
    /// 末尾が `/` の項目（無視したディレクトリ、未追跡のネストしたリポジトリ）。配下もその状態
    private var directoryStatuses: [WorkspacePath: FileGitStatus] = [:]
    /// 配下に変更（無視を除く）があるディレクトリ
    private var changedDirectories: Set<WorkspacePath> = []

    /// 状態のない表（読み込み済みでないとき）
    public static let empty = FileGitStatusMap()

    private init() {}

    /// 読み込み済みならその状態から作る。それ以外は空
    public init(state: RepositoryState) {
        if case .loaded(let snapshot) = state {
            self.init(status: snapshot.status, mapping: snapshot.mapping)
        } else {
            self.init()
        }
    }

    public init(status: RepositoryStatus, mapping: RepositoryPathMapping) {
        for entry in status.entries {
            let (path, status) = Self.status(of: entry)
            guard let workspacePath = mapping.workspacePath(for: path) else { continue }
            if path.bytes.last == UInt8(ascii: "/") {
                directoryStatuses[workspacePath] = status
            } else {
                statuses[workspacePath] = status
            }
            guard status != .ignored else { continue }
            var parent = workspacePath.parent
            while let directory = parent, changedDirectories.insert(directory).inserted {
                parent = directory.parent
            }
        }
    }

    /// `path` の状態。無視・未追跡のディレクトリの配下は、そのディレクトリの状態。なければ nil
    public func status(of path: WorkspacePath) -> FileGitStatus? {
        if let status = statuses[path] ?? directoryStatuses[path] {
            return status
        }
        guard !directoryStatuses.isEmpty else { return nil }
        // ルートも見る（無視したディレクトリそのものをワークスペースとして開いたとき、その項目はルートになる）
        var parent = path.parent
        while let directory = parent {
            if let status = directoryStatuses[directory] {
                return status
            }
            parent = directory.parent
        }
        return nil
    }

    /// `directory` の配下に変更（無視を除く）があるか
    public func containsChanges(_ directory: WorkspacePath) -> Bool {
        changedDirectories.contains(directory)
    }

    /// 項目の状態。追跡中は、削除、追加・名前変更・コピー（ステージ済み）、変更の順に決める
    static func status(of entry: StatusEntry) -> (RepoPath, FileGitStatus) {
        switch entry {
        case .conflict(let conflict):
            return (conflict.path, .conflicted)
        case .untracked(let path):
            return (path, .untracked)
        case .ignored(let path):
            return (path, .ignored)
        case .tracked(let change):
            let status: FileGitStatus = if change.staged == .deleted || change.unstaged == .deleted {
                .deleted
            } else {
                switch change.staged {
                case .added?: .added
                case .renamed?: .renamed
                case .copied?: .copied
                default: .modified
                }
            }
            return (change.path, status)
        }
    }
}

extension RepositoryState {
    /// ウィンドウのサブタイトルに出す名前（仕様 WS-03）。読み込み済みならブランチ名、detached なら短いハッシュ（7 文字）。
    /// それ以外（リポジトリでない、制限モード、使えない、読み込み中）と、最初のコミットの前の detached は nil
    public var branchDisplayName: String? {
        guard case .loaded(let snapshot) = self else { return nil }
        switch snapshot.status.branch.head {
        case .branch(let name):
            return name
        case .detached:
            return snapshot.status.branch.commit.map { String($0.hex.prefix(7)) }
        }
    }
}
