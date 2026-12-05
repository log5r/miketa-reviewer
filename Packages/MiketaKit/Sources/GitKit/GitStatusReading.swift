import Foundation

/// リポジトリの場所（設計書 5.2）
public struct RepositoryLocation: Sendable, Hashable {
    /// 作業ツリーの根
    public var workTree: URL
    /// この作業ツリーの git ディレクトリ。ワークツリーでは `<共通>/worktrees/<名前>`
    public var gitDirectory: URL
    /// 共通の git ディレクトリ
    public var commonGitDirectory: URL

    public init(workTree: URL, gitDirectory: URL, commonGitDirectory: URL) {
        self.workTree = workTree
        self.gitDirectory = gitDirectory
        self.commonGitDirectory = commonGitDirectory
    }

    /// ワークツリー（`.git` がファイル）か
    public var isLinkedWorktree: Bool {
        gitDirectory.standardizedFileURL.path(percentEncoded: false)
            != commonGitDirectory.standardizedFileURL.path(percentEncoded: false)
    }
}

/// 内容の出どころ（仕様 DF-13）
public enum BlobSource: Sendable, Hashable {
    case head
    /// インデックスのステージ 0
    case index
    /// リビジョン（`HEAD~1`、ブランチ名、コミット ID など）
    case revision(String)
}

/// 内容の形（設計書 5.2）
public enum BlobForm: Sendable, Hashable {
    /// 生の blob。インデックス対 HEAD の比較に使う
    case stored
    /// 作業ツリーの形（改行コード、working-tree-encoding、smudge を通す）。作業ツリーとの比較に使う
    case workingTree
}

/// リポジトリの状態と内容の読み取り（設計書 5.1）
public protocol GitStatusReading: Sendable {
    /// 状態。未追跡はファイル単位。`includeIgnored` のときは無視したファイルとディレクトリも入れる
    func status(includeIgnored: Bool) async throws -> RepositoryStatus
    /// 内容。そのパスがない、リビジョンがない、blob でない（ディレクトリ、サブモジュール）ときは nil
    func readBlob(_ source: BlobSource, path: RepoPath, form: BlobForm) async throws -> Data?
    /// git の一覧（仕様 NAV-01）。追跡中のファイルと、無視されていない未追跡ファイル。リポジトリ全体のパス
    func listFiles() async throws -> [RepoPath]
    /// 作業ツリーのファイルの内容（T55。ワークスペースの外の差分のタブ。設計書 2.5）。
    ///
    /// シンボリックリンクはたどらず、リンク先のパスの文字列（`readlink(2)` のバイト列。git の blob と同じ）を返す。
    /// ない、通常のファイルでもリンクでもない（ディレクトリ、サブモジュール）ときは nil。
    /// - Throws: 大きさが `maxSize` を超えれば `CocoaError(.fileReadTooLarge)`。読めなければ `POSIXError`
    func readWorkingTreeFile(_ path: RepoPath, maxSize: Int64) async throws -> Data?
}

/// Git の操作の口（設計書 5.1）。ワークスペースのホストが、信頼済みのときだけ返す。
///
/// 領域のプロトコル（`GitCommitting`、`GitBranching`、`GitRemoteOperating`）は、
/// それぞれを作るタスクがこの合成に足す
public typealias GitClient = GitStatusReading & GitIndexWriting & SnapshotStore & GitCommitting & GitBranching & GitRemoteOperating
