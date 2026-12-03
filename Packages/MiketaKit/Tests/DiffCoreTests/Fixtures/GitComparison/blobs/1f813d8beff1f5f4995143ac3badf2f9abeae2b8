import Foundation

/// 開こうとしているフォルダを解決した結果。ウィンドウ同士で同じフォルダかを比べるために使う（WS-02）。
struct WorkspaceFolder {
    /// シンボリックリンクを解決した絶対パスのファイル URL（ディレクトリ）
    let url: URL
    /// 実行中のフォルダの同一性
    let identity: Identity

    /// フォルダの同一性。`URLResourceKey.fileResourceIdentifierKey` の値で比べる（設計書 2.2）。
    ///
    /// 実行中のウィンドウ同士の比較だけに使い、永続化のキーには使わない（キーは設計書 7.1 の正規化パス）。
    struct Identity: Equatable {
        fileprivate let rawValue: any NSObjectProtocol

        static func == (lhs: Identity, rhs: Identity) -> Bool {
            lhs.rawValue.isEqual(rhs.rawValue)
        }
    }

    /// フォルダを開けなかった理由。
    enum ResolutionError: Error, Equatable {
        /// ファイル URL でない
        case notAFileURL(URL)
        /// 存在しないか、アクセスできない
        case unreachable(URL)
        /// フォルダでない（ファイルなど）
        case notAFolder(URL)
    }

    /// `url` が指すフォルダを解決する。
    ///
    /// `fileResourceIdentifierKey` はシンボリックリンクをたどらない（リンク自体の値を返す。実機、macOS 27.2）。
    /// そのため、先に `realpath(3)` でリンクを解決してから値を取る。
    init(resolving url: URL) throws(ResolutionError) {
        guard url.isFileURL else { throw .notAFileURL(url) }
        guard let resolvedPath = Self.realPath(of: url) else { throw .unreachable(url) }
        let resolvedURL = URL(filePath: resolvedPath, directoryHint: .isDirectory)
        let values: URLResourceValues
        do {
            values = try resolvedURL.resourceValues(forKeys: [.isDirectoryKey, .fileResourceIdentifierKey])
        } catch {
            throw .unreachable(url)
        }
        guard values.isDirectory == true else { throw .notAFolder(url) }
        guard let identifier = values.fileResourceIdentifier else { throw .unreachable(url) }
        self.url = resolvedURL
        self.identity = Identity(rawValue: identifier)
    }

    private static func realPath(of url: URL) -> String? {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
