import Foundation

/// 状態の保存先のルートと、その下の配置（設計書 7.1、7.2）。
///
/// ルートはパッケージが決めず、呼び出し側が渡す。アプリは `~/Library/Application Support/MiketaReviewer/`、
/// テストは一時ディレクトリを渡す（設計書 10.2）。
public struct StateStorage: Sendable, Hashable {
    /// 保存先のルート
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    /// 信頼の記録（`trust.json`。T05）
    public var trustFileURL: URL {
        rootURL.appending(path: "trust.json", directoryHint: .notDirectory)
    }

    /// ワークスペースごとの状態のディレクトリ（`workspaces/<識別子>/`）
    public func workspaceDirectoryURL(for id: WorkspaceID) -> URL {
        rootURL
            .appending(path: "workspaces", directoryHint: .isDirectory)
            .appending(path: id.hexDigest, directoryHint: .isDirectory)
    }

    /// スナップショットのアプリ専用の除外（`workspaces/<識別子>/snapshot-exclude`。設計 5.4、7.1。T36）。
    ///
    /// gitignore の形。アプリはこのファイルを作らず、あれば記録で使う
    public func snapshotExcludeFileURL(for id: WorkspaceID) -> URL {
        workspaceDirectoryURL(for: id).appending(path: "snapshot-exclude", directoryHint: .notDirectory)
    }
}
