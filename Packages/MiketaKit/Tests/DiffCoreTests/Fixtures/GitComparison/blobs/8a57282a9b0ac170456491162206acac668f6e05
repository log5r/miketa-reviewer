import CryptoKit
import Foundation

/// ワークスペースの識別子（設計書 7.1、7.2）。正規化（`realpath(3)`）と識別子を受け持つ。
///
/// 識別子は正規化パスの UTF-8 のバイト列の SHA-256 を 16 進の小文字で表したもので、
/// 状態の保存先 `workspaces/<識別子>/` の名前に使う。保存先の配置は `StateStorage` が受け持つ。
public struct WorkspaceID: Hashable, Sendable {
    /// `realpath(3)` で正規化した絶対パス
    public let normalizedPath: String
    /// SHA-256 の 64 文字の 16 進表記（小文字）
    public let hexDigest: String

    /// 正規化済みのパスから識別子を求める。パスの UTF-8 のバイト列をハッシュする。
    ///
    /// 呼び出し側が `normalizedPath(of:)` で正規化を済ませたパスを渡す。本イニシャライザは正規化しない。
    public init(normalizedPath: String) {
        self.normalizedPath = normalizedPath
        let digest = SHA256.hash(data: Data(normalizedPath.utf8))
        hexDigest = digest.map { String(format: "%02x", $0) }.joined()
    }

    /// フォルダの URL を `realpath(3)` で正規化してから識別子を求める。
    public init(folder: URL) throws {
        try self.init(normalizedPath: Self.normalizedPath(of: folder))
    }

    /// `realpath(3)` で得た絶対パスを返す（設計書 7.1 の「正規化パス」）。
    ///
    /// シンボリックリンク、`..`、末尾のスラッシュを解決し、大文字小文字を区別しないボリュームでは
    /// 大文字小文字を実際の名前にそろえる（実機）。
    public static func normalizedPath(of url: URL) throws -> String {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else {
            throw WorkspaceError.pathResolutionFailed(errno: errno)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// `WorkspaceKit` のエラー（設計書 9 章）。ユーザーに見せる文字列は持たない。
public enum WorkspaceError: Error, Equatable, Sendable {
    /// `realpath(3)` が失敗した。値はそのときの `errno`
    case pathResolutionFailed(errno: Int32)
    /// 状態のファイル（設計書 7.2）を書けなかった。値は `errno`
    case stateFileFailed(errno: Int32)

    // ファイル系（設計書 3.5）
    /// 項目がない
    case itemNotFound(WorkspacePath)
    /// 作成・移動・複製の先が既にある。`.absent` の書き込みで既にある
    case itemExists(WorkspacePath)
    /// ディレクトリであるべきものがディレクトリでない
    case notADirectory(WorkspacePath)
    /// 読み書きの対象が通常のファイルでない（ディレクトリなど）
    case notARegularFile(WorkspacePath)
    /// 権限がない
    case permissionDenied(WorkspacePath)
    /// 読み込みの上限を超えた。値はファイルのサイズ
    case fileTooLarge(WorkspacePath, size: Int64)
    /// 書き込みの前提（`.unchanged`）が崩れた。読み込み中に変わり続けた
    case modifiedOnDisk(WorkspacePath)
    /// ゴミ箱に移せない（ゴミ箱のないボリュームなど）
    case trashUnavailable(WorkspacePath)
    /// 監視を始められない
    case watchUnavailable
    /// ほかのファイルシステムのエラー（容量不足、読み取り専用など）。値は `errno`
    case fileSystemFailed(WorkspacePath, errno: Int32)
    /// 名前の検証に当たらない（T14。設計 3.5）
    case invalidName(FileNameProblem)
}
