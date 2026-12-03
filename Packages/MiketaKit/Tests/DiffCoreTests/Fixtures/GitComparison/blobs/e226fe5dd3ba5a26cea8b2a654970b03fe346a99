import Foundation
import Synchronization
import WorkspaceKit

/// テスト用のメモリ上のホスト。一覧と監視だけを実装し、ほかの操作は失敗させる。
/// ファイルの内容（`fileContents`）を渡したときは、読み書きとスタンプをそれに任せる（T13）。
///
/// 一覧の呼び出しを記録し、指定したパスの一覧を止めておける（`hold(_:)`、`release(_:)`）。
/// 監視は `emit(_:)` で通知を流す。偽物は呼び出し元の実行場所で動く（設計 3.5）。
final class FakeWorkspaceHost: WorkspaceHost {
    enum Call: Equatable {
        case watch
        case list(WorkspacePath)
    }

    private struct Gate {
        var waiters: [CheckedContinuation<Void, Never>] = []
        var arrivals = 0
    }

    private struct State {
        /// ディレクトリのパス → 直下の項目
        var directories: [WorkspacePath: [String: FileEntry]] = [.root: [:]]
        /// リンクを通した論理的なパスの一覧を、実体のディレクトリで答える
        var linkTargets: [WorkspacePath: WorkspacePath] = [:]
        var failures: [WorkspacePath: WorkspaceError] = [:]
        var calls: [Call] = []
        var held: Set<WorkspacePath> = []
        var gates: [WorkspacePath: Gate] = [:]
        var arrivalWaiters: [(path: WorkspacePath, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var watchError: WorkspaceError?
        var watchHeld = false
        var watchGate: CheckedContinuation<Void, Never>?
        var watchArrivalWaiter: CheckedContinuation<Void, Never>?
        var watchArrived = false
        var watchContinuation: AsyncStream<[FileSystemEvent]>.Continuation?
        var watchTerminated = false
        var terminationWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())
    /// ファイルの読み書きとスタンプを任せる先。nil なら読み書きを失敗させる
    let fileContents: FakeFileContents?

    init(fileContents: FakeFileContents? = nil) {
        self.fileContents = fileContents
    }

    // MARK: - 内容

    func addFile(_ path: String, size: Int64 = 0) {
        let path = WorkspacePath(path)!
        add(FileEntry(path: path, kind: .file, stamp: FileStamp(modificationSeconds: 0, modificationNanoseconds: 0, size: size)))
    }

    func addDirectory(_ path: String) {
        let path = WorkspacePath(path)!
        add(FileEntry(path: path, kind: .directory))
        state.withLock { state in
            if state.directories[path] == nil { state.directories[path] = [:] }
        }
    }

    /// ディレクトリへのリンク。`target` がワークスペース内なら、リンクを通した一覧はその中身を返す
    func addDirectoryLink(_ path: String, target: String?, outsideContents: [String] = []) {
        let path = WorkspacePath(path)!
        let targetPath = target.map { WorkspacePath($0)! }
        add(FileEntry(path: path, kind: .symbolicLink(SymbolicLinkTarget(kind: .directory, pathInWorkspace: targetPath))))
        state.withLock { state in
            if let targetPath {
                state.linkTargets[path] = targetPath
            } else {
                var children: [String: FileEntry] = [:]
                for name in outsideContents {
                    children[name] = FileEntry(path: path.appending(name), kind: .directory)
                }
                state.directories[path] = children
            }
        }
    }

    func add(_ entry: FileEntry) {
        state.withLock { state in
            guard let parent = entry.path.parent else { return }
            state.directories[parent, default: [:]][entry.name] = entry
        }
    }

    func remove(_ path: String) {
        let path = WorkspacePath(path)!
        state.withLock { state in
            guard let parent = path.parent else { return }
            state.directories[parent]?[path.name] = nil
            for key in state.directories.keys where key.isSelfOrDescendant(of: path) {
                state.directories[key] = nil
            }
        }
    }

    func move(_ source: String, to destination: String) {
        let source = WorkspacePath(source)!
        let destination = WorkspacePath(destination)!
        state.withLock { state in
            guard let sourceParent = source.parent, let destinationParent = destination.parent,
                  let entry = state.directories[sourceParent]?[source.name] else { return }
            state.directories[sourceParent]?[source.name] = nil
            state.directories[destinationParent, default: [:]][destination.name] =
                FileEntry(path: destination, kind: entry.kind, stamp: entry.stamp)
            let moved = state.directories.filter { $0.key.isSelfOrDescendant(of: source) }
            for (key, children) in moved {
                state.directories[key] = nil
                let newKey = key.replacingPrefix(source, with: destination)!
                var newChildren: [String: FileEntry] = [:]
                for (name, child) in children {
                    newChildren[name] = FileEntry(path: newKey.appending(name), kind: child.kind, stamp: child.stamp)
                }
                state.directories[newKey] = newChildren
            }
        }
    }

    func setFailure(_ error: WorkspaceError?, for path: String) {
        state.withLock { $0.failures[WorkspacePath(path)!] = error }
    }

    // MARK: - 呼び出しの記録と一覧の停止

    var calls: [Call] { state.withLock { $0.calls } }

    var listedPaths: [WorkspacePath] {
        calls.compactMap { if case .list(let path) = $0 { path } else { nil } }
    }

    func clearCalls() {
        state.withLock { $0.calls.removeAll() }
    }

    /// `path` の一覧を、`release(_:)` まで止める
    func hold(_ path: String) {
        _ = state.withLock { $0.held.insert(WorkspacePath(path)!) }
    }

    /// 止めていた一覧を進め、以後は止めない
    func release(_ path: String) {
        let path = WorkspacePath(path)!
        let waiters = state.withLock { state in
            state.held.remove(path)
            let waiters = state.gates[path]?.waiters ?? []
            state.gates[path]?.waiters = []
            return waiters
        }
        waiters.forEach { $0.resume() }
    }

    /// 止めている一覧のうち、最後に届いたものだけを進める。ほかは止めたまま
    func releaseLatest(_ path: String) {
        let path = WorkspacePath(path)!
        let waiter = state.withLock { $0.gates[path]?.waiters.popLast() }
        waiter?.resume()
    }

    /// 止めている `path` の一覧に、`count` 回目の呼び出しが届くまで待つ
    func waitUntilHeld(_ path: String, count: Int = 1) async {
        let path = WorkspacePath(path)!
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state in
                if (state.gates[path]?.arrivals ?? 0) >= count { return true }
                state.arrivalWaiters.append((path, count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    // MARK: - 監視

    func failWatch(with error: WorkspaceError) {
        state.withLock { $0.watchError = error }
    }

    /// `watchChanges` を `releaseWatch()` まで止める
    func holdWatch() {
        state.withLock { $0.watchHeld = true }
    }

    func releaseWatch() {
        let gate = state.withLock { state in
            state.watchHeld = false
            let gate = state.watchGate
            state.watchGate = nil
            return gate
        }
        gate?.resume()
    }

    /// 止めている `watchChanges` に呼び出しが届くまで待つ
    func waitUntilWatchHeld() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state in
                if state.watchArrived { return true }
                state.watchArrivalWaiter = continuation
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// 監視の通知を流す
    func emit(_ events: [FileSystemEvent]) {
        let continuation = state.withLock { $0.watchContinuation }
        continuation?.yield(events)
    }

    /// 監視の流れを終える（ホストの監視が止まった）
    func finishWatch() {
        let continuation = state.withLock { $0.watchContinuation }
        continuation?.finish()
    }

    var isWatchTerminated: Bool { state.withLock { $0.watchTerminated } }

    /// 監視が止まるまで待つ
    func waitForWatchTermination() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = state.withLock { state in
                if state.watchTerminated { return true }
                state.terminationWaiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    // MARK: - FileListing

    func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry] {
        // 読み始めた時点の中身を返す。止めている間に中身が変わっても反映しない（キャンセルは無視して返す）
        let (mustWait, result): (Bool, Result<[FileEntry], WorkspaceError>) = state.withLock { state in
            state.calls.append(.list(path))
            let result: Result<[FileEntry], WorkspaceError>
            if let failure = state.failures[path] {
                result = .failure(failure)
            } else if let children = state.directories[Self.resolve(path, linkTargets: state.linkTargets)] {
                result = .success(children.values.map { FileEntry(path: path.appending($0.name), kind: $0.kind, stamp: $0.stamp) })
            } else {
                result = .failure(.itemNotFound(path))
            }
            return (state.held.contains(path), result)
        }
        if mustWait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let (proceed, arrived) = state.withLock { state in
                    state.gates[path, default: Gate()].arrivals += 1
                    let arrivals = state.gates[path]!.arrivals
                    let ready = state.arrivalWaiters.filter { $0.path == path && $0.count <= arrivals }
                    state.arrivalWaiters.removeAll { $0.path == path && $0.count <= arrivals }
                    if state.held.contains(path) {
                        state.gates[path]!.waiters.append(continuation)
                        return (false, ready)
                    }
                    return (true, ready)
                }
                arrived.forEach { $0.continuation.resume() }
                if proceed { continuation.resume() }
            }
        }
        return try result.get()
    }

    /// リンクを通した論理的なパスを、実体のパスにする
    private static func resolve(_ path: WorkspacePath, linkTargets: [WorkspacePath: WorkspacePath]) -> WorkspacePath {
        var resolved = WorkspacePath.root
        for name in path.components {
            resolved = resolved.appending(name)
            if let target = linkTargets[resolved] { resolved = target }
        }
        return resolved
    }

    func entry(at path: WorkspacePath) async throws -> FileEntry? {
        state.withLock { state in
            guard let parent = path.parent else { return FileEntry(path: .root, kind: .directory) }
            return state.directories[parent]?[path.name]
        }
    }

    func walk(from path: WorkspacePath, skippingDirectoriesNamed: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    // MARK: - FileChangeWatching

    func watchChanges(excluding directories: [WorkspacePath]) async throws -> AsyncStream<[FileSystemEvent]> {
        let mustWait = state.withLock { state in
            state.calls.append(.watch)
            return state.watchHeld
        }
        if mustWait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let (proceed, arrival) = state.withLock { state in
                    state.watchArrived = true
                    let arrival = state.watchArrivalWaiter
                    state.watchArrivalWaiter = nil
                    if state.watchHeld {
                        state.watchGate = continuation
                        return (false, arrival)
                    }
                    return (true, arrival)
                }
                arrival?.resume()
                if proceed { continuation.resume() }
            }
        }
        if let error = state.withLock({ $0.watchError }) { throw error }
        let (stream, continuation) = AsyncStream.makeStream(of: [FileSystemEvent].self)
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            let waiters = state.withLock { state in
                state.watchTerminated = true
                let waiters = state.terminationWaiters
                state.terminationWaiters = []
                return waiters
            }
            waiters.forEach { $0.resume() }
        }
        state.withLock { $0.watchContinuation = continuation }
        return stream
    }

    // MARK: - 使わない操作

    func readFile(at path: WorkspacePath, maxSize: Int64) async throws -> FileContents {
        guard let fileContents else { throw WorkspaceError.itemNotFound(path) }
        return try await fileContents.readFile(at: path, maxSize: maxSize)
    }

    func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp {
        guard let fileContents else { throw WorkspaceError.permissionDenied(path) }
        return try await fileContents.writeFile(data, to: path, precondition: precondition)
    }

    func stamp(at path: WorkspacePath) async throws -> FileStamp? {
        try await fileContents?.stamp(at: path)
    }

    func createDirectory(at path: WorkspacePath) async throws {
        throw WorkspaceError.permissionDenied(path)
    }

    func moveItem(at source: WorkspacePath, to destination: WorkspacePath) async throws -> PathMove {
        throw WorkspaceError.permissionDenied(source)
    }

    func copyItem(at source: WorkspacePath, to destination: WorkspacePath) async throws {
        throw WorkspaceError.permissionDenied(source)
    }

    func trashItem(at path: WorkspacePath) async throws {
        throw WorkspaceError.permissionDenied(path)
    }

    func namesAreCaseSensitive(in directory: WorkspacePath) async throws -> Bool { false }
}
