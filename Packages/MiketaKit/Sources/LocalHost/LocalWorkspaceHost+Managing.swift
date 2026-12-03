import Foundation
import WorkspaceKit

/// `FileManaging` の実装
extension LocalWorkspaceHost {
    @concurrent
    public func createDirectory(at path: WorkspacePath) async throws {
        guard !path.isRoot else { throw WorkspaceError.itemExists(path) }
        guard mkdir(absolutePathForNewItem(path), 0o777) == 0 else {
            throw POSIXSupport.error(errno, path: path)
        }
    }

    @concurrent
    public func moveItem(at source: WorkspacePath, to destination: WorkspacePath) async throws -> PathMove {
        guard !source.isRoot, !destination.isRoot else { throw WorkspaceError.permissionDenied(source) }
        do {
            // FileManager は移動先が既にあれば失敗し、大文字小文字だけの名前変更は成功する（設計 3.5）
            try FileManager.default.moveItem(atPath: absolutePath(source), toPath: absolutePathForNewItem(destination))
        } catch {
            throw POSIXSupport.error(fromFoundation: error, existsPath: destination, missingPath: source)
        }
        return PathMove(source: source, destination: destination)
    }

    @concurrent
    public func copyItem(at source: WorkspacePath, to destination: WorkspacePath) async throws {
        guard !destination.isRoot else { throw WorkspaceError.itemExists(destination) }
        do {
            try FileManager.default.copyItem(atPath: absolutePath(source), toPath: absolutePathForNewItem(destination))
        } catch {
            throw POSIXSupport.error(fromFoundation: error, existsPath: destination, missingPath: source)
        }
    }

    @concurrent
    public func trashItem(at path: WorkspacePath) async throws {
        _ = try await moveToTrash(at: path)
    }

    /// ゴミ箱に移し、ゴミ箱の中の移動先の URL を返す（プロトコルの外の入口。設計 3.5）。
    /// ゴミ箱に同じ名前があると別の名前で入るので、移動先はこの戻り値でだけ知ることができる。
    /// `trashDirectory` があれば、ゴミ箱の代わりにそこへ移す
    @concurrent
    public func moveToTrash(at path: WorkspacePath) async throws -> URL {
        guard !path.isRoot else { throw WorkspaceError.permissionDenied(path) }
        if let trashDirectory {
            return try moveItem(at: path, into: trashDirectory)
        }
        do {
            var resulting: NSURL?
            try FileManager.default.trashItem(at: fileURL(for: path), resultingItemURL: &resulting)
            guard let resulting else { throw WorkspaceError.trashUnavailable(path) }
            return resulting as URL
        } catch let error as WorkspaceError {
            throw error
        } catch let error as CocoaError where error.code == .featureUnsupported {
            throw WorkspaceError.trashUnavailable(path)
        } catch {
            throw POSIXSupport.error(fromFoundation: error, existsPath: path, missingPath: path)
        }
    }

    /// ゴミ箱の代わりのディレクトリへ移す。同じ名前があれば、名前の後ろに UUID を足す
    private func moveItem(at path: WorkspacePath, into directory: URL) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var destination = directory.appending(path: path.name, directoryHint: .notDirectory)
            if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
                destination = directory.appending(path: path.name + " " + UUID().uuidString, directoryHint: .notDirectory)
            }
            try FileManager.default.moveItem(atPath: absolutePath(path), toPath: destination.path(percentEncoded: false))
            return destination
        } catch {
            throw POSIXSupport.error(fromFoundation: error, existsPath: path, missingPath: path)
        }
    }

    @concurrent
    public func namesAreCaseSensitive(in directory: WorkspacePath) async throws -> Bool {
        let result = pathconf(absolutePath(directory), _PC_CASE_SENSITIVE)
        guard result >= 0 else { throw POSIXSupport.error(errno, path: directory) }
        return result == 1
    }
}
