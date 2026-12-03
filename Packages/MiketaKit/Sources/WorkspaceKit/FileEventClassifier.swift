/// 監視のイベントを、作業ツリーと `.git` の系統に分ける（設計 3.4、3.5）。
public enum FileEventClassifier {
    /// 分類の結果
    public struct Route: Sendable, Equatable {
        /// 作業ツリーの系統に送るイベント。送らなければ nil
        public var workTree: FileSystemEvent?
        /// `.git` の系統に送るか
        public var repository: Bool

        public init(workTree: FileSystemEvent?, repository: Bool) {
            self.workTree = workTree
            self.repository = repository
        }

        public static let ignored = Route(workTree: nil, repository: false)
    }

    /// Git のディレクトリの名前
    public static let gitDirectoryName = ".git"

    /// ホストに渡す除外（ディレクトリだけ）。負荷を減らすためのもので、捨てるかどうかは `route(_:)` が決める
    public static let hostExclusions: [WorkspacePath] = [
        WorkspacePath.root.appending(gitDirectoryName).appending("objects"),
        WorkspacePath.root.appending(gitDirectoryName).appending("miketa"),
    ]

    /// `.git` の直下で、配下を含めて無視するディレクトリ
    static let ignoredGitDirectories: Set<String> = ["objects", "miketa"]
    /// `.git` の直下で無視するファイル
    static let ignoredGitFiles: Set<String> = ["FETCH_HEAD", "COMMIT_EDITMSG"]

    public static func route(_ event: FileSystemEvent) -> Route {
        let components = event.path.components
        guard let first = components.first else {
            // ルート自身。配下の見直しは .git にも及ぶ
            return Route(workTree: event, repository: event.scope == .subtree)
        }
        if first == gitDirectoryName {
            return Route(workTree: nil, repository: !isIgnoredInGitDirectory(Array(components.dropFirst())))
        }
        // 入れ子のリポジトリの .git の中は、どちらの系統にも送らない（ツリーは .git を表示しない。FT-01）
        if components.dropFirst().contains(gitDirectoryName) {
            return .ignored
        }
        return Route(workTree: event, repository: false)
    }

    /// `.git` からの相対の要素で、無視する名前か
    static func isIgnoredInGitDirectory(_ rest: [String]) -> Bool {
        guard let head = rest.first else { return false }
        if ignoredGitDirectories.contains(head) { return true }
        if rest.count == 1 && ignoredGitFiles.contains(head) { return true }
        if let last = rest.last, last.hasSuffix(".lock") { return true }
        return false
    }
}
