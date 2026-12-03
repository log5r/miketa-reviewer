import Foundation
import GitKit

/// ワークスペースのパス（`WorkspacePath`）とリポジトリのパス（`RepoPath`）の変換（設計 3.5）。
///
/// ワークスペースのルートが作業ツリーの根と一致するとは限らない（サブフォルダを開いた場合。設計 7.12）。
/// 作業ツリーの根からワークスペースのルートまでの要素（`workspacePrefix`）を前に足し、または取り除く。
public struct RepositoryPathMapping: Sendable, Hashable {
    /// 作業ツリーの根からワークスペースのルートまでの要素。一致すれば空
    public let workspacePrefix: [String]

    /// - Parameters:
    ///   - workspaceRoot: ワークスペースのルート。シンボリックリンクを解決した形
    ///   - workTree: 作業ツリーの根（`RepositoryLocation.workTree`）。同じくシンボリックリンクを解決した形
    /// - Returns: ワークスペースのルートが作業ツリーの外なら nil
    public init?(workspaceRoot: URL, workTree: URL) {
        let root = Self.components(of: workspaceRoot)
        let tree = Self.components(of: workTree)
        // 要素は String の等しさ（正準等価）で比べる。NFC と NFD の違いで外れないようにする
        guard root.count >= tree.count, zip(root, tree).allSatisfy({ $0 == $1 }) else { return nil }
        workspacePrefix = Array(root.dropFirst(tree.count))
    }

    /// 要素を直接与える（テスト、作業ツリーの根とルートの関係が既に分かっているとき）
    public init(workspacePrefix: [String]) {
        self.workspacePrefix = workspacePrefix
    }

    /// ワークスペースのパスに当たるリポジトリのパス。
    ///
    /// NFC にしてからバイト列にする（macOS の git は `core.precomposeunicode` が既定で真で、パスを NFC で記録するため）
    public func repoPath(for path: WorkspacePath) -> RepoPath {
        let joined = (workspacePrefix + path.components).joined(separator: "/")
        return RepoPath(joined.precomposedStringWithCanonicalMapping)
    }

    /// リポジトリのパスに当たるワークスペースのパス。
    ///
    /// - Returns: UTF-8 として解釈できない、ワークスペースの外にある、要素として使えない名前を含むときは nil。
    ///   末尾の `/`（無視したディレクトリ。設計 5.2）は除く。ワークスペースのルートそのものなら `.root`
    public func workspacePath(for path: RepoPath) -> WorkspacePath? {
        guard var string = String(validating: path.bytes, as: UTF8.self) else { return nil }
        if string.hasSuffix("/") {
            string.removeLast()
        }
        let parts = string.isEmpty ? [] : string.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= workspacePrefix.count,
              zip(parts, workspacePrefix).allSatisfy({ $0 == $1 })
        else { return nil }
        return WorkspacePath(components: Array(parts.dropFirst(workspacePrefix.count)))
    }

    /// 絶対パスの要素。空の要素と `.` を除く。
    ///
    /// `standardizedFileURL` は使わない（存在するパスでだけ先頭の `/private` を取り除くので、
    /// `/private/tmp` と `/private/tmp/存在しない名前` で形が揃わない）。`..` は解決しない（どちらも実体のパスで受ける）
    private static func components(of url: URL) -> [String] {
        url.path(percentEncoded: false)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." }
    }
}
