/// ブランチの一覧、切り替え、作成（設計書 5.1。仕様 GIT-05）
public protocol GitBranching: Sendable {
    /// ローカルとリモートのブランチ（`refs/heads/` と `refs/remotes/`）。上流と ahead/behind を含む
    func branches() async throws -> [Ref]

    /// ブランチの名前として使えるか（`check-ref-format --branch`）
    func isValidBranchName(_ name: String) async throws -> Bool

    /// ローカルのブランチに切り替える。リモートに 1 つだけある名前なら、追跡するブランチを作って切り替える。
    ///
    /// 未コミットの変更が上書きされるときは git が断る（`GitError.commandFailed`。作業ツリーは変わらない）。
    /// - Throws: 名前が不正なら、git を呼ばずに `GitBranchError.invalidName`
    func switchBranch(_ name: String) async throws

    /// HEAD からブランチを作る。`switchingTo` なら作った後に切り替える
    ///
    /// - Throws: 名前が不正なら、git を呼ばずに `GitBranchError.invalidName`
    func createBranch(_ name: String, switchingTo: Bool) async throws
}

public enum GitBranchError: Error, Sendable, Hashable {
    /// ブランチの名前として使えない
    case invalidName(String)
}
