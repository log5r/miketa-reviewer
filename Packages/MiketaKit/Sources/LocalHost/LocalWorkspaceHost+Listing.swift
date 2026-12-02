import Foundation
import WorkspaceKit

/// `FileListing` の実装
extension LocalWorkspaceHost {
    /// キャンセルを確かめる間隔（項目の数）
    static let cancellationCheckInterval = 256
    /// `walk` が 1 回に流す項目の数の目安
    static let walkChunkSize = 1000

    @concurrent
    public func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry] {
        try listDirectory(path)
    }

    @concurrent
    public func entry(at path: WorkspacePath) async throws -> FileEntry? {
        let absolute = absolutePath(path)
        guard let info = try POSIXSupport.lstatOrNil(absolute, path: path) else { return nil }
        return makeEntry(path: path, info: info, absolute: absolute)
    }

    public func walk(from path: WorkspacePath, skippingDirectoriesNamed skipped: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: [FileEntry].self, throwing: (any Error).self)
        let task = Task {
            do {
                try await walkTree(from: path, skipping: skipped, continuation: continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: - 実装

    @concurrent
    private func walkTree(
        from start: WorkspacePath,
        skipping skipped: Set<String>,
        continuation: AsyncThrowingStream<[FileEntry], any Error>.Continuation
    ) async throws {
        var pending = [start]
        var buffer: [FileEntry] = []
        var isStart = true
        while let directory = pending.popLast() {
            try Task.checkCancellation()
            let entries: [FileEntry]
            do {
                entries = try listDirectory(directory)
            } catch let error as WorkspaceError where !isStart {
                // 配下の読めないディレクトリは飛ばす。始点が読めないときだけ失敗にする
                Self.logger.info("走査で読めないディレクトリを飛ばした: \(directory.description), \(String(describing: error))")
                continue
            }
            isStart = false
            for entry in entries where entry.kind == .directory && !skipped.contains(entry.name) {
                pending.append(entry.path)
            }
            buffer.append(contentsOf: entries)
            if buffer.count >= Self.walkChunkSize {
                continuation.yield(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty { continuation.yield(buffer) }
    }

    /// 直下の項目を読む。名前は保存されたとおりの形のまま返す
    func listDirectory(_ path: WorkspacePath) throws -> [FileEntry] {
        let absolute = absolutePath(path)
        let fd = open(absolute, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXSupport.error(errno, path: path) }
        guard let dir = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw POSIXSupport.error(code, path: path)
        }
        defer { closedir(dir) }

        var entries: [FileEntry] = []
        var count = 0
        while true {
            errno = 0
            guard let item = readdir(dir) else {
                if errno != 0 { throw POSIXSupport.error(errno, path: path) }
                break
            }
            let name = withUnsafeBytes(of: item.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            count += 1
            if count % Self.cancellationCheckInterval == 0 { try Task.checkCancellation() }
            guard WorkspacePath.isValidComponent(name) else { continue }

            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                continue   // 読む間に消えた
            }
            let childPath = path.appending(name)
            entries.append(makeEntry(path: childPath, info: info, absolute: absolute + "/" + name))
        }
        try Task.checkCancellation()
        return entries
    }

    /// `lstat` の結果から項目を作る
    func makeEntry(path: WorkspacePath, info: stat, absolute: String) -> FileEntry {
        if POSIXSupport.isRegularFile(info) {
            return FileEntry(path: path, kind: .file, stamp: POSIXSupport.stamp(of: info))
        }
        if POSIXSupport.isDirectory(info) {
            return FileEntry(path: path, kind: .directory)
        }
        if POSIXSupport.isSymbolicLink(info) {
            return FileEntry(path: path, kind: .symbolicLink(symbolicLinkTarget(absolute)))
        }
        return FileEntry(path: path, kind: .other)
    }

    private func symbolicLinkTarget(_ absolute: String) -> SymbolicLinkTarget {
        var info = stat()
        guard stat(absolute, &info) == 0, let resolved = Self.realPath(absolute) else {
            return SymbolicLinkTarget(kind: .unresolved)
        }
        let kind: SymbolicLinkTarget.Kind =
            if POSIXSupport.isRegularFile(info) { .file }
            else if POSIXSupport.isDirectory(info) { .directory }
            else { .other }
        return SymbolicLinkTarget(kind: kind, pathInWorkspace: workspacePath(forAbsolutePath: resolved))
    }
}
