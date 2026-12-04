import Foundation
import GitKit

// ワークスペースのホストのファイル系の API（設計 3.5）。
// 要件には @concurrent を付けない（設計 3.1 の設定で nonisolated(nonsending) になる）。
// ローカルの実装は I/O をするメソッドに @concurrent を付ける。

/// 一覧（ファイルツリー、索引）
public protocol FileListing: Sendable {
    /// 直下の項目。順序は決めない。並べ替えと表示対象の規則（FT-01）はモデルが持つ
    func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry]
    /// 1 項目の情報。存在しなければ nil
    func entry(at path: WorkspacePath) async throws -> FileEntry?
    /// 配下の全項目を塊で流す（NAV-01 の索引）。シンボリックリンクはたどらず、指定した名前のディレクトリには入らない。
    /// 消費側が反復をやめると走査を止める
    func walk(from path: WorkspacePath, skippingDirectoriesNamed: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error>
}

/// 読み書き（文書）
public protocol FileContentAccessing: Sendable {
    /// 内容と、同じ時点のスタンプ。サイズが `maxSize` を超えれば `WorkspaceError.fileTooLarge`
    func readFile(at path: WorkspacePath, maxSize: Int64) async throws -> FileContents
    /// アトミックに書き、書いた内容のスタンプを返す。新規ファイルの作成もこれで行う（`.absent`）
    func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp
    /// 内容を読まずにスタンプを得る。存在しなければ nil
    func stamp(at path: WorkspacePath) async throws -> FileStamp?
    /// シンボリックリンクなら、リンク先のパスの文字列（`readlink(2)` のバイト列）。リンクをたどらない。
    /// リンクでなければ nil。存在しなければ `WorkspaceError.itemNotFound`
    func readSymbolicLink(at path: WorkspacePath) async throws -> Data?
}

/// ファイル操作
public protocol FileManaging: Sendable {
    /// 既にあれば `WorkspaceError.itemExists`
    func createDirectory(at path: WorkspacePath) async throws
    /// 名前変更と移動。移動先が既にあれば `WorkspaceError.itemExists`（大文字小文字だけの名前変更は成功する）
    func moveItem(at source: WorkspacePath, to destination: WorkspacePath) async throws -> PathMove
    /// 複製、ペースト。ディレクトリは配下ごと。移動先が既にあれば `WorkspaceError.itemExists`
    func copyItem(at source: WorkspacePath, to destination: WorkspacePath) async throws
    /// ゴミ箱に移す。できないボリュームでは `WorkspaceError.trashUnavailable`
    func trashItem(at path: WorkspacePath) async throws
    /// そのディレクトリのボリュームが名前の大文字小文字を区別するか（名前の検証に使う）
    func namesAreCaseSensitive(in directory: WorkspacePath) async throws -> Bool
}

/// 変更の購読
public protocol FileChangeWatching: Sendable {
    /// 監視を始めてから返る。呼ぶたびに独立した購読になり、消費側が反復をやめると監視を止める。
    /// `directories` は負荷を減らすための除外で、ホストは守らなくてもよい
    func watchChanges(excluding directories: [WorkspacePath]) async throws -> AsyncStream<[FileSystemEvent]>
}

/// ファイル系の領域の合成
public typealias WorkspaceFileSystem = FileListing & FileContentAccessing & FileManaging & FileChangeWatching

/// Git の口（設計 3.5、5.1）。リポジトリを開いて `GitClient` を返す
public protocol GitRepositoryOpening: Sendable {
    /// ワークスペースのリポジトリを開く。git の実行ファイルの探索と版の検査（設計 4.3、4.4）、リポジトリの検出（設計 5.2）を行う。
    ///
    /// `TrustedGitAccess` は `RepositoryModel` が信頼済みのときだけ作る。これがなければ呼べないので、
    /// 制限モードでは `GitClient` を得られない（仕様 WS-07、NFR-11）。
    /// - Returns: リポジトリでなければ `.notRepository`
    /// - Throws: git が使えない（ローカルのホストでは `GitError`）、`CancellationError`
    func openGitRepository(_ access: TrustedGitAccess) async throws -> GitRepositoryAvailability

    /// ルートで `git init` を実行する（仕様 GIT-10。T37）。リポジトリがないときの操作なので、`GitClient` ではなくここに置く
    func initializeGitRepository(_ access: TrustedGitAccess) async throws
}

/// 信頼済みのワークスペースで git を使うことの証（設計 3.5）。
///
/// 初期化子は `WorkspaceKit` の内部にあり、`RepositoryModel` が `session.trust` が `.trusted` のときだけ作る
public struct TrustedGitAccess: Sendable {
    init() {}
}

/// リポジトリを開いた結果（設計 3.5）
public enum GitRepositoryAvailability: Sendable {
    case repository(any GitClient, RepositoryLocation)
    /// リポジトリでない（仕様 WS-06）
    case notRepository
}

/// ワークスペースのホスト。ファイル系と Git の口（T34）の合成
public typealias WorkspaceHost = WorkspaceFileSystem & GitRepositoryOpening

/// 監視のイベント。「このパスが変わったかもしれないので見直す」という意味だけを持つ（設計 3.5）
public struct FileSystemEvent: Sendable, Hashable {
    public var path: WorkspacePath
    public var scope: ChangeScope

    public init(path: WorkspacePath, scope: ChangeScope) {
        self.path = path
        self.scope = scope
    }
}

/// 見直す範囲
public enum ChangeScope: Sendable, Hashable {
    /// そのパスの存在、種類、スタンプを見直す
    case item
    /// そのパスと配下のすべてを見直す
    case subtree
}
