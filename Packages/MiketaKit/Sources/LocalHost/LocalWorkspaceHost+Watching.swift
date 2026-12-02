import Foundation
import WorkspaceKit

/// `FileChangeWatching` の実装
extension LocalWorkspaceHost {
    /// FSEvents の監視を始めてから返る（設計 3.5）。`IgnoreSelf` は付けない（設計 3.4）
    public func watchChanges(excluding directories: [WorkspacePath]) async throws -> AsyncStream<[FileSystemEvent]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [FileSystemEvent].self)
        let host = self
        guard let box = FSEventStreamBox(
            path: rootPath,
            excluding: directories.map(absolutePath),
            latency: Self.eventLatency,
            handler: { paths, flags in
                let events = FSEventTranslation.events(paths: paths, flags: flags) {
                    host.workspacePath(forAbsolutePath: $0)
                }
                if !events.isEmpty { continuation.yield(events) }
            }
        ) else {
            Self.logger.error("FSEvents の監視を始められなかった: \(host.rootPath)")
            continuation.finish()
            throw WorkspaceError.watchUnavailable
        }
        continuation.onTermination = { _ in box.stop() }
        return stream
    }
}
