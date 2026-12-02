import Foundation
import WorkspaceKit

/// POSIX の呼び出しの結果を `WorkspaceKit` の型に写す
enum POSIXSupport {
    static func stamp(of info: stat) -> FileStamp {
        FileStamp(
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int32(info.st_mtimespec.tv_nsec),
            size: Int64(info.st_size)
        )
    }

    static func isRegularFile(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFREG }
    static func isDirectory(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }
    static func isSymbolicLink(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFLNK }

    /// `lstat`。なければ nil。ほかの失敗は投げる
    static func lstatOrNil(_ absolute: String, path: WorkspacePath) throws -> stat? {
        var info = stat()
        if lstat(absolute, &info) == 0 { return info }
        let code = errno
        if code == ENOENT || code == ENOTDIR { return nil }
        throw error(code, path: path)
    }

    /// `stat`（リンクをたどる）。なければ nil。ほかの失敗は投げる
    static func statOrNil(_ absolute: String, path: WorkspacePath) throws -> stat? {
        var info = stat()
        if stat(absolute, &info) == 0 { return info }
        let code = errno
        if code == ENOENT || code == ENOTDIR { return nil }
        throw error(code, path: path)
    }

    /// `errno` を `WorkspaceError` に写す
    static func error(_ code: Int32, path: WorkspacePath) -> WorkspaceError {
        switch code {
        case ENOENT: .itemNotFound(path)
        case EEXIST, ENOTEMPTY: .itemExists(path)
        case ENOTDIR: .notADirectory(path)
        case EISDIR: .notARegularFile(path)
        case EACCES, EPERM: .permissionDenied(path)
        default: .fileSystemFailed(path, errno: code)
        }
    }

    /// Foundation の `FileManager` が投げたエラーを `WorkspaceError` に写す。
    /// `existsPath` は「既にある」とき、`missingPath` は「ない」ときに添えるパス
    static func error(fromFoundation error: any Error, existsPath: WorkspacePath, missingPath: WorkspacePath) -> any Error {
        if error is CancellationError || error is WorkspaceError { return error }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case CocoaError.fileWriteFileExists.rawValue:
                return WorkspaceError.itemExists(existsPath)
            case CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue:
                return WorkspaceError.itemNotFound(missingPath)
            case CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue:
                return WorkspaceError.permissionDenied(missingPath)
            default:
                break
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
                let code = Int32(underlying.code)
                return code == EEXIST ? WorkspaceError.itemExists(existsPath) : Self.error(code, path: missingPath)
            }
            return WorkspaceError.fileSystemFailed(missingPath, errno: EIO)
        }
        if nsError.domain == NSPOSIXErrorDomain {
            let code = Int32(nsError.code)
            return code == EEXIST ? WorkspaceError.itemExists(existsPath) : Self.error(code, path: missingPath)
        }
        return WorkspaceError.fileSystemFailed(missingPath, errno: EIO)
    }
}
