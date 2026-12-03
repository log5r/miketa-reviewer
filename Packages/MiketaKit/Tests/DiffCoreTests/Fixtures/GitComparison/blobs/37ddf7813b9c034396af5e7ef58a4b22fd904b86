import Foundation
import ProcessKit
import WorkspaceKit

/// ローカルのフォルダを開いたワークスペースのホスト。
///
/// - Note: プロジェクトの骨組みの段階で、`WorkspaceKit` と `ProcessKit` の両方に依存する配線を
///   確かめるために置いた最小の型である。設計書 1.1 の `WorkspaceHost` のローカル実装
///   （FileManager、FSEvents、macOS の実装の組み立て）として、フェーズ 1 で作り直す。
public struct LocalWorkspaceHost: Sendable {
    /// 正規化したフォルダの URL（設計書 7.1）
    public let folder: URL
    /// ワークスペースの識別子（設計書 7.1）
    public let workspaceID: WorkspaceID

    private let runner = ProcessRunner()

    /// `folder` を正規化して、ホストを作る。
    public init(folder: URL) throws {
        let normalizedPath = try WorkspaceID.normalizedPath(of: folder)
        self.folder = URL(filePath: normalizedPath, directoryHint: .isDirectory)
        self.workspaceID = WorkspaceID(normalizedPath: normalizedPath)
    }

    /// ワークスペースのフォルダを作業ディレクトリにして、実行ファイルを 1 回実行する。
    public func run(executable: URL, arguments: [String] = []) async throws -> CommandResult {
        try await runner.run(executable: executable, arguments: arguments, workingDirectory: folder)
    }
}
