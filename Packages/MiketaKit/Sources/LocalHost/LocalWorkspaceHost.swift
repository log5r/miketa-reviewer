import Foundation
import os
import WorkspaceKit

/// ローカルのフォルダを開いたワークスペースのホスト（設計 1.1、3.5）。
///
/// ファイル系の I/O をするメソッドには `@concurrent` を付け、メインアクターから呼んでもメインスレッドの外で動かす。
/// 手元の URL との変換（`rootURL`、`fileURL(for:)`、`workspacePath(for:)`）は、この具体型だけが持つ。
public struct LocalWorkspaceHost: WorkspaceHost {
    /// `realpath(3)` で正規化したルートのパス（設計 7.1）
    public let rootPath: String
    /// 正規化したルートの URL
    public let rootURL: URL
    /// ワークスペースの識別子（設計 7.1）
    public let workspaceID: WorkspaceID

    /// ルートのパスの要素。FSEvents のパスから相対パスを求めるのに使う
    let rootComponents: [String]

    /// FSEvents の latency（設計 3.5）
    static let eventLatency: TimeInterval = 0.1

    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "LocalHost.fs")

    /// ゴミ箱の代わりに項目を移すディレクトリ。nil ならユーザーのゴミ箱（設計 3.5、10.2）
    public let trashDirectory: URL?
    /// git の実行の設定（T34。設計 3.5）。nil なら git を使えない（`openGitRepository` は `GitError.gitNotFound` を投げる）
    public let gitConfiguration: LocalGitConfiguration?
    /// スナップショットのアプリ専用の除外のファイル（設計 5.4、7.1。T36）。nil なら使わない
    public let snapshotExcludeFile: URL?
    /// エージェントの CLI の設定（T63。設計 2.5、6.7）。nil ならエージェントを使えない
    public let agentConfiguration: LocalAgentConfiguration?

    /// `folder` を正規化して、ホストを作る。
    ///
    /// - Parameters:
    ///   - trashDirectory: 渡すと、ゴミ箱に移す操作はユーザーのゴミ箱の代わりにそのディレクトリへ移す
    ///     （テストと UI テストが、ユーザーのゴミ箱に項目を残さないため）
    ///   - git: git の実行の設定。省くと git を使えない（ファイル系だけを使うテストのホスト）
    ///   - snapshotExcludeFile: スナップショットのアプリ専用の除外（ワークスペースの状態の `snapshot-exclude`）
    ///   - agents: エージェントの CLI の設定。省くとエージェントを使えない
    public init(
        folder: URL,
        trashDirectory: URL? = nil,
        git: LocalGitConfiguration? = nil,
        snapshotExcludeFile: URL? = nil,
        agents: LocalAgentConfiguration? = nil
    ) throws {
        let normalizedPath = try WorkspaceID.normalizedPath(of: folder)
        rootPath = normalizedPath
        rootURL = URL(filePath: normalizedPath, directoryHint: .isDirectory)
        workspaceID = WorkspaceID(normalizedPath: normalizedPath)
        rootComponents = Self.pathComponents(normalizedPath)
        self.trashDirectory = trashDirectory
        gitConfiguration = git
        self.snapshotExcludeFile = snapshotExcludeFile
        agentConfiguration = agents
    }

    // MARK: - パスの変換

    /// ワークスペースのパスに当たる絶対パス。要素は渡された形のまま使う（既存の項目を指すため。設計 3.5）
    func absolutePath(_ path: WorkspacePath) -> String {
        path.isRoot ? rootPath : rootPath + "/" + path.description
    }

    /// ホストが新しく作る項目の絶対パス。親は渡された形のまま、新しい名前は `fileSystemRepresentation` を通した形にする
    func absolutePathForNewItem(_ path: WorkspacePath) -> String {
        guard let parent = path.parent else { return rootPath }
        return absolutePath(parent) + "/" + Self.fileSystemName(path.name)
    }

    /// Finder や Foundation と同じ形（`fileSystemRepresentation`）にした名前
    static func fileSystemName(_ name: String) -> String {
        String(cString: (name as NSString).fileSystemRepresentation)
    }

    /// 手元の URL。アプリが Quick Look、Finder に表示、NSWorkspace、ペーストボードに使う
    public func fileURL(for path: WorkspacePath) -> URL {
        URL(filePath: absolutePath(path), directoryHint: .inferFromPath)
    }

    /// 手元の URL に当たるワークスペースのパス。ワークスペースの外なら nil。
    /// シンボリックリンクは解決する。存在しない項目は親を解決して求める
    public func workspacePath(for url: URL) -> WorkspacePath? {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        if let resolved = Self.realPath(path) {
            return workspacePath(forAbsolutePath: resolved)
        }
        let parentURL = url.standardizedFileURL.deletingLastPathComponent()
        guard let parent = Self.realPath(parentURL.path(percentEncoded: false)),
              let parentPath = workspacePath(forAbsolutePath: parent),
              WorkspacePath.isValidComponent(url.lastPathComponent)
        else { return nil }
        return parentPath.appending(url.lastPathComponent)
    }

    /// 実体の絶対パス（FSEvents が返すもの、`realpath(3)` の結果）に当たるワークスペースのパス。外なら nil
    func workspacePath(forAbsolutePath absolute: String) -> WorkspacePath? {
        let components = Self.pathComponents(absolute)
        guard components.count >= rootComponents.count,
              zip(components, rootComponents).allSatisfy({ $0 == $1 })
        else { return nil }
        return WorkspacePath(components: Array(components.dropFirst(rootComponents.count)))
    }

    static func pathComponents(_ absolute: String) -> [String] {
        absolute.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
