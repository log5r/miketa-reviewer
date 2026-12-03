import Darwin
import Foundation
import WorkspaceKit

/// `FileChangeWatching` の実装
extension LocalWorkspaceHost {
    /// FSEvents の監視を始めてから返る（設計 3.5）。`IgnoreSelf` は付けない（設計 3.4）。
    ///
    /// git ディレクトリがルートの外にあるとき（ワークツリー、サブモジュール、サブフォルダを開いたとき）は、
    /// それも監視し、変化をルート直下の `.git` の配下のパスとして流す（設計 3.4）。git は実行しない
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
        var boxes = [box]
        for directory in Self.externalGitDirectories(forRoot: rootPath) {
            if let external = Self.watchGitDirectory(directory, continuation: continuation) {
                boxes.append(external)
            } else {
                // ルートの監視は続ける。リポジトリの状態は、作業ツリーの変化と手動の読み直しでだけ更新される
                Self.logger.error("git ディレクトリの監視を始められなかった: \(directory)")
            }
        }
        let allBoxes = boxes
        continuation.onTermination = { _ in allBoxes.forEach { $0.stop() } }
        return stream
    }

    /// ルートの外の git ディレクトリを監視する。変化は `.git/<相対パス>` として流す
    private static func watchGitDirectory(
        _ directory: String,
        continuation: AsyncStream<[FileSystemEvent]>.Continuation
    ) -> FSEventStreamBox? {
        let directoryComponents = pathComponents(directory)
        let gitDirectory = WorkspacePath.root.appending(FileEventClassifier.gitDirectoryName)
        return FSEventStreamBox(
            path: directory,
            excluding: [directory + "/objects"],
            latency: eventLatency,
            handler: { paths, flags in
                let events = FSEventTranslation.events(paths: paths, flags: flags) { path in
                    let components = pathComponents(path)
                    guard components.count >= directoryComponents.count,
                          zip(components, directoryComponents).allSatisfy({ $0 == $1 })
                    else { return nil }
                    return WorkspacePath(components: [FileEventClassifier.gitDirectoryName] + components.dropFirst(directoryComponents.count))
                }.map { event in
                    // 欠落やルートの変化はルートの見直しとして届く。git ディレクトリの外には及ばないので `.git` の見直しにする
                    event.path.isRoot ? FileSystemEvent(path: gitDirectory, scope: .subtree) : event
                }
                if !events.isEmpty { continuation.yield(events) }
            }
        )
    }

    // MARK: - git ディレクトリの探索（設計 3.4）

    /// ルートの外にあり、監視すべき git ディレクトリ（実体のパス）。
    ///
    /// ルートから上へ `.git` を探し、その git ディレクトリと共通の git ディレクトリを返す。共通の git ディレクトリが
    /// git ディレクトリを含むときは、共通の方だけを返す（FSEvents は配下も監視する）。ルートの中にあるものは返さない
    static func externalGitDirectories(forRoot rootPath: String) -> [String] {
        guard let (gitDirectory, commonDirectory) = gitDirectories(forRoot: rootPath) else { return [] }
        var directories: [String] = []
        if isSelfOrDescendant(gitDirectory, of: commonDirectory) {
            directories = [commonDirectory]
        } else {
            directories = [gitDirectory, commonDirectory]
        }
        return directories.filter { !isSelfOrDescendant($0, of: rootPath) }
    }

    /// ルートから上へ `.git`（ディレクトリかファイル）を探し、git ディレクトリと共通の git ディレクトリを返す。
    ///
    /// git の既定と同じく、ファイルシステムの境界を越えない。`GIT_DIR` と `GIT_CEILING_DIRECTORIES` は見ない
    static func gitDirectories(forRoot rootPath: String) -> (gitDirectory: String, commonDirectory: String)? {
        var directory = rootPath
        var rootDevice: dev_t?
        while true {
            var directoryInfo = stat()
            guard stat(directory, &directoryInfo) == 0 else { return nil }
            if let rootDevice, directoryInfo.st_dev != rootDevice { return nil }
            rootDevice = directoryInfo.st_dev

            let dotGit = directory == "/" ? "/.git" : directory + "/.git"
            var info = stat()
            if lstat(dotGit, &info) == 0 {
                let kind = info.st_mode & S_IFMT
                var gitDirectory: String?
                if kind == S_IFDIR {
                    gitDirectory = realPath(dotGit)
                } else if kind == S_IFREG {
                    gitDirectory = gitDirectoryFromFile(dotGit, relativeTo: directory)
                }
                if let gitDirectory {
                    return (gitDirectory, commonDirectory(of: gitDirectory))
                }
            }
            guard directory != "/" else { return nil }
            let parent = (directory as NSString).deletingLastPathComponent
            directory = parent.isEmpty ? "/" : parent
        }
    }

    /// `.git` ファイル（`gitdir: <パス>`）が指す git ディレクトリの実体のパス
    private static func gitDirectoryFromFile(_ file: String, relativeTo directory: String) -> String? {
        guard let data = FileManager.default.contents(atPath: file),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let prefix = "gitdir: "
        guard let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix(prefix) else { return nil }
        return resolve(String(line.dropFirst(prefix.count)), relativeTo: directory)
    }

    /// `commondir` があればそれが指す共通の git ディレクトリ、なければ git ディレクトリ自身
    private static func commonDirectory(of gitDirectory: String) -> String {
        guard let data = FileManager.default.contents(atPath: gitDirectory + "/commondir"),
              let text = String(data: data, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first,
              let resolved = resolve(String(line), relativeTo: gitDirectory)
        else { return gitDirectory }
        return resolved
    }

    private static func resolve(_ path: String, relativeTo directory: String) -> String? {
        let absolute = path.hasPrefix("/") ? path : directory + "/" + path
        return realPath(absolute)
    }

    private static func isSelfOrDescendant(_ path: String, of ancestor: String) -> Bool {
        let components = pathComponents(path)
        let ancestorComponents = pathComponents(ancestor)
        return components.count >= ancestorComponents.count
            && zip(components, ancestorComponents).allSatisfy { $0 == $1 }
    }
}
