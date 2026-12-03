import Darwin
import Foundation
import LocalHost
import Synchronization
import WorkspaceKit

/// 一時ディレクトリ。`NSTemporaryDirectory()` は `/var` → `/private/var` のリンクの下にある
final class TemporaryDirectory: Sendable {
    /// 正規化していないパス（`/var/folders/…`）
    let path: String

    init() throws {
        path = NSTemporaryDirectory() + "LocalHostTests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }

    var url: URL { URL(filePath: path, directoryHint: .isDirectory) }

    func makeHost() throws -> LocalWorkspaceHost { try LocalWorkspaceHost(folder: url) }

    /// POSIX で書く（名前は渡したとおりに保存される）
    func write(_ relative: String, _ contents: String = "") {
        let fd = open(path + "/" + relative, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        precondition(fd >= 0, "書けない: \(relative)")
        _ = contents.utf8CString.withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count - 1) }
        close(fd)
    }

    func makeDirectory(_ relative: String) {
        precondition(mkdir(path + "/" + relative, 0o755) == 0 || errno == EEXIST)
    }

    func contents(_ relative: String) -> String? {
        FileManager.default.contents(atPath: path + "/" + relative).map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ relative: String) -> Bool {
        var info = stat()
        return lstat(path + "/" + relative, &info) == 0
    }

    /// ディレクトリに保存されている名前（`readdir` の生の形）
    func storedNames(in relative: String = "") -> [String] {
        let directory = relative.isEmpty ? path : path + "/" + relative
        guard let dir = opendir(directory) else { return [] }
        defer { closedir(dir) }
        var names: [String] = []
        while let item = readdir(dir) {
            let name = withUnsafeBytes(of: item.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}

func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

/// 名前の Unicode スカラーの並び（NFC と NFD を区別して比べるため）
func scalars(_ string: String) -> [UInt32] { string.unicodeScalars.map(\.value) }

/// 条件が満たされるまで待つ。待ち時間の上限は長めに取る
func eventually(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// 監視のストリームを読み続けて、届いたものを溜める
final class Collector<Element: Sendable>: Sendable {
    private final class Storage: Sendable {
        let received = Mutex<[Element]>([])
    }

    private let storage = Storage()
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<Element>) {
        let storage = storage
        task = Task {
            for await element in stream {
                storage.received.withLock { $0.append(element) }
            }
        }
    }

    var elements: [Element] { storage.received.withLock { $0 } }

    func stop() { task.cancel() }

    deinit { stop() }
}

extension Collector where Element == [FileSystemEvent] {
    /// 届いたイベントのパス
    var paths: Set<WorkspacePath> { Set(elements.flatMap { $0.map(\.path) }) }

    /// ルートの見直し（通知の欠落など）が届いたか。届いた試行では、個々のパスが届かないことを確かめられない
    var hasRootRescan: Bool { elements.contains { $0.contains { $0.path == .root && $0.scope == .subtree } } }
}

/// 監視の通知を、渡す前に記録する（変化の流れに入る前の入力で、分類を確かめられない区間を見分ける）。
/// `holdAfter(_:)` で目印を決めると、目印を含む通知を渡した後、`release()` まで次の通知を渡さない
/// （目印より後の入力が、目印の出力より前に処理されないようにする）
final class RecordingWatcher: FileChangeWatching {
    private struct Hold {
        var marker: WorkspacePath?
        var released = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let base: any FileChangeWatching
    private let received = Mutex<[[FileSystemEvent]]>([])
    private let hold = Mutex(Hold())

    init(_ base: any FileChangeWatching) {
        self.base = base
    }

    /// 渡した通知（渡した順）
    var batches: [[FileSystemEvent]] { received.withLock { $0 } }

    /// `marker` を含む通知を渡したら、`release()` まで次を渡さない
    func holdAfter(_ marker: WorkspacePath) {
        hold.withLock { $0 = Hold(marker: marker) }
    }

    /// 止めている通知を渡し始める
    func release() {
        let waiter = hold.withLock { hold in
            hold.released = true
            hold.marker = nil
            let waiter = hold.waiter
            hold.waiter = nil
            return waiter
        }
        waiter?.resume()
    }

    func watchChanges(excluding directories: [WorkspacePath]) async throws -> AsyncStream<[FileSystemEvent]> {
        let events = try await base.watchChanges(excluding: directories)
        let (stream, continuation) = AsyncStream.makeStream(of: [FileSystemEvent].self)
        let task = Task { [self] in
            for await batch in events {
                received.withLock { $0.append(batch) }
                continuation.yield(batch)
                await waitIfHolding(after: batch)
            }
            continuation.finish()
        }
        continuation.onTermination = { [self] _ in
            task.cancel()
            release()
        }
        return stream
    }

    private func waitIfHolding(after batch: [FileSystemEvent]) async {
        guard let marker = hold.withLock({ $0.marker }), batch.contains(where: { $0.path == marker }) else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = hold.withLock { hold in
                if hold.released || hold.marker != marker { return true }
                hold.waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

/// 別のプロセスでシェルのコマンドを実行する
func runShell(_ command: String, in directory: String) throws {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = ["-c", command]
    process.currentDirectoryURL = URL(filePath: directory)
    try process.run()
    process.waitUntilExit()
    precondition(process.terminationStatus == 0, "コマンドが失敗した: \(command)")
}

/// テストがゴミ箱に移した項目を消す。対象は `LocalWorkspaceHost.moveToTrash(at:)` が返した URL だけにする
/// （ゴミ箱に同じ名前のユーザーの項目があっても、名前を推測して消さないため）
func removeFromTrash(_ trashed: URL) throws {
    precondition(trashed.pathComponents.contains(".Trash"), "ゴミ箱の外の項目は消さない")
    try FileManager.default.removeItem(at: trashed)
}
