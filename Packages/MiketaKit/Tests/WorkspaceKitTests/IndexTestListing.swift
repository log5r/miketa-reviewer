import Foundation
import Synchronization
import WorkspaceKit

/// ファイル名の索引のテスト用のメモリ上の一覧。`walk` を実装する（設計 3.5 と同じく、リンクはたどらず、
/// 指定した名前のディレクトリには入らない）。走査は `chunkSize` 件ずつ流し、`holdWalk(afterChunks:)` で途中で止められる。
final class IndexTestListing: FileListing {
    private struct State {
        var entries: [WorkspacePath: FileEntry] = [:]
        var chunkSize = 2
        /// 走査をこの数の塊を流した後で止める
        var holdAfterChunks: Int?
        var gate: CheckedContinuation<Void, Never>?
        var holdWaiters: [CheckedContinuation<Void, Never>] = []
        var isHolding = false
        var walkCount = 0
        var terminatedWalks = 0
        var terminationWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    init(chunkSize: Int = 2) {
        state.withLock { $0.chunkSize = chunkSize }
    }

    // MARK: - 内容

    func addFile(_ path: String) {
        add(FileEntry(path: WorkspacePath(path)!, kind: .file, stamp: FileStamp(modificationSeconds: 0, modificationNanoseconds: 0, size: 0)))
    }

    func addDirectory(_ path: String) {
        add(FileEntry(path: WorkspacePath(path)!, kind: .directory))
    }

    func addLink(_ path: String, to kind: SymbolicLinkTarget.Kind) {
        add(FileEntry(path: WorkspacePath(path)!, kind: .symbolicLink(SymbolicLinkTarget(kind: kind))))
    }

    func addOther(_ path: String) {
        add(FileEntry(path: WorkspacePath(path)!, kind: .other))
    }

    /// 項目を足す。親のディレクトリがなければ作る
    func add(_ entry: FileEntry) {
        state.withLock { state in
            var parent = entry.path.parent
            while let directory = parent, !directory.isRoot, state.entries[directory] == nil {
                state.entries[directory] = FileEntry(path: directory, kind: .directory)
                parent = directory.parent
            }
            state.entries[entry.path] = entry
        }
    }

    /// 項目と配下を除く
    func remove(_ path: String) {
        let path = WorkspacePath(path)!
        state.withLock { state in
            state.entries = state.entries.filter { !$0.key.isSelfOrDescendant(of: path) }
        }
    }

    /// 名前変更・移動（配下ごと）
    func move(_ source: String, to destination: String) {
        let source = WorkspacePath(source)!
        let destination = WorkspacePath(destination)!
        state.withLock { state in
            let moved = state.entries.filter { $0.key.isSelfOrDescendant(of: source) }
            for (path, entry) in moved {
                state.entries[path] = nil
                let newPath = path.replacingPrefix(source, with: destination)!
                state.entries[newPath] = FileEntry(path: newPath, kind: entry.kind, stamp: entry.stamp)
            }
        }
    }

    // MARK: - 走査の停止

    /// 走査を、`count` 個の塊を流した後で止める
    func holdWalk(afterChunks count: Int) {
        state.withLock { $0.holdAfterChunks = count }
    }

    /// 止めた走査が止まるまで待つ
    func waitUntilWalkHeld() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state in
                if state.isHolding { return true }
                state.holdWaiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// 止めた走査を進め、以後は止めない
    func releaseWalk() {
        let gate = state.withLock { state in
            state.holdAfterChunks = nil
            state.isHolding = false
            let gate = state.gate
            state.gate = nil
            return gate
        }
        gate?.resume()
    }

    var walkCount: Int { state.withLock { $0.walkCount } }
    var terminatedWalks: Int { state.withLock { $0.terminatedWalks } }

    /// 走査の流れが終わる（消費側がやめるか、流し終える）まで待つ
    func waitForWalkTermination(count: Int = 1) async {
        while terminatedWalks < count {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let done = state.withLock { state in
                    if state.terminatedWalks >= count { return true }
                    state.terminationWaiters.append(continuation)
                    return false
                }
                if done { continuation.resume() }
            }
        }
    }

    // MARK: - FileListing

    func contents(ofDirectory path: WorkspacePath) async throws -> [FileEntry] {
        try state.withLock { state in
            if !path.isRoot {
                guard let entry = state.entries[path] else { throw WorkspaceError.itemNotFound(path) }
                guard entry.kind == .directory else { throw WorkspaceError.notADirectory(path) }
            }
            return state.entries.values.filter { $0.path.parent == path }
        }
    }

    func entry(at path: WorkspacePath) async throws -> FileEntry? {
        if path.isRoot { return FileEntry(path: .root, kind: .directory) }
        return state.withLock { $0.entries[path] }
    }

    func walk(from start: WorkspacePath, skippingDirectoriesNamed skipped: Set<String>) -> AsyncThrowingStream<[FileEntry], any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: [FileEntry].self, throwing: (any Error).self)
        state.withLock { $0.walkCount += 1 }
        let task = Task { [self] in
            do {
                // 始点が読めなければ失敗する
                _ = try await contents(ofDirectory: start)
                let all = depthFirst(from: start, skipping: skipped)
                let size = state.withLock { $0.chunkSize }
                var sent = 0
                for chunkStart in stride(from: 0, to: all.count, by: size) {
                    try Task.checkCancellation()
                    continuation.yield(Array(all[chunkStart..<min(chunkStart + size, all.count)]))
                    sent += 1
                    await holdIfNeeded(afterChunks: sent)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { [weak self] _ in
            task.cancel()
            guard let self else { return }
            let waiters = state.withLock { state in
                state.terminatedWalks += 1
                let waiters = state.terminationWaiters
                state.terminationWaiters = []
                return waiters
            }
            waiters.forEach { $0.resume() }
        }
        return stream
    }

    /// 配下の全項目（名前の順。リンクと除外の名前のディレクトリには入らない）
    private func depthFirst(from start: WorkspacePath, skipping skipped: Set<String>) -> [FileEntry] {
        state.withLock { state in
            var result: [FileEntry] = []
            var pending = [start]
            while let directory = pending.popLast() {
                let children = state.entries.values
                    .filter { $0.path.parent == directory }
                    .sorted { $0.path.description < $1.path.description }
                result += children
                for child in children.reversed() where child.kind == .directory && !skipped.contains(child.name) {
                    pending.append(child.path)
                }
            }
            return result
        }
    }

    private func holdIfNeeded(afterChunks sent: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (proceed, waiters) = state.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                guard let limit = state.holdAfterChunks, sent >= limit else { return (true, []) }
                state.isHolding = true
                state.gate = continuation
                let waiters = state.holdWaiters
                state.holdWaiters = []
                return (false, waiters)
            }
            waiters.forEach { $0.resume() }
            if proceed { continuation.resume() }
        }
    }
}
