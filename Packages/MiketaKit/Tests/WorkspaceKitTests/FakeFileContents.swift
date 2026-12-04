import Foundation
import Synchronization
import WorkspaceKit

/// テスト用のメモリ上のファイルの内容（`FileContentAccessing`）。開いている文書の一覧と保存のテストで使う。
///
/// 読み込みを記録し、指定したパスの読み込みを止めておける（`hold(_:)`、`release(_:)`）。
/// 書き込みは前提（`WritePrecondition`）を確かめてから中身とスタンプを変え、記録する。書き込みも止めておける
/// （`holdWrites(_:)`、`releaseWrites(_:)`）。偽物は呼び出し元の実行場所で動く（設計 3.5）。
final class FakeFileContents: FileContentAccessing {
    private struct State {
        var files: [WorkspacePath: Data] = [:]
        /// シンボリックリンクのリンク先（T43）。`files` より先に引く
        var symbolicLinks: [WorkspacePath: Data] = [:]
        /// ファイルごとの更新時刻（秒）。スタンプは（この秒、0、サイズ）
        var modificationSeconds: [WorkspacePath: Int64] = [:]
        var writeFailures: [WorkspacePath: WorkspaceError] = [:]
        var writes: [Write] = []
        var heldWrites: Set<WorkspacePath> = []
        var writeWaiters: [WorkspacePath: [CheckedContinuation<Void, Never>]] = [:]
        var writeArrivalWaiters: [(path: WorkspacePath, continuation: CheckedContinuation<Void, Never>)] = []
        /// 次に書くときの更新時刻（秒）
        var nextWriteSeconds: Int64 = 100
        var failures: [WorkspacePath: WorkspaceError] = [:]
        var stampFailures: [WorkspacePath: WorkspaceError] = [:]
        var reads: [WorkspacePath] = []
        var stamps: [WorkspacePath] = []
        var held: Set<WorkspacePath> = []
        var waiters: [WorkspacePath: [CheckedContinuation<Void, Never>]] = [:]
        var arrivalWaiters: [(path: WorkspacePath, continuation: CheckedContinuation<Void, Never>)] = []
    }

    /// 書き込みの記録
    struct Write: Equatable {
        var path: WorkspacePath
        var data: Data
        var precondition: WritePrecondition
    }

    private let state = Mutex(State())

    static let stamp = FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 0)

    /// ファイルを置く。スタンプは（`modificationSeconds`、0、サイズ）
    func setFile(_ path: String, _ contents: String, modificationSeconds: Int64 = 1) {
        setFile(path, bytes: Array(contents.utf8), modificationSeconds: modificationSeconds)
    }

    func setFile(_ path: String, bytes: [UInt8], modificationSeconds: Int64 = 1) {
        let path = WorkspacePath(path)!
        state.withLock { state in
            state.files[path] = Data(bytes)
            state.modificationSeconds[path] = modificationSeconds
        }
    }

    /// シンボリックリンクを置く。`readFile` は通常のファイルの内容だけを返す（リンク先は読まない）
    func setSymbolicLink(_ path: String, to target: String) {
        state.withLock { $0.symbolicLinks[WorkspacePath(path)!] = Data(target.utf8) }
    }

    func remove(_ path: String) {
        state.withLock { $0.files[WorkspacePath(path)!] = nil }
    }

    /// `source` 自身と配下のファイルを `destination` へ動かす（スタンプは変えない。`rename(2)` と同じ）
    func move(_ source: WorkspacePath, to destination: WorkspacePath) {
        state.withLock { state in
            for path in state.files.keys where path.isSelfOrDescendant(of: source) {
                let target = path.replacingPrefix(source, with: destination)!
                state.files[target] = state.files.removeValue(forKey: path)
                state.modificationSeconds[target] = state.modificationSeconds.removeValue(forKey: path)
            }
        }
    }

    /// `source` 自身と配下のファイルを `destination` へ写す
    func copy(_ source: WorkspacePath, to destination: WorkspacePath) {
        state.withLock { state in
            for path in state.files.keys where path.isSelfOrDescendant(of: source) {
                let target = path.replacingPrefix(source, with: destination)!
                state.files[target] = state.files[path]
                state.modificationSeconds[target] = state.modificationSeconds[path]
            }
        }
    }

    /// `path` 自身と配下のファイルを消す
    func removeItems(under path: WorkspacePath) {
        state.withLock { state in
            for key in state.files.keys where key.isSelfOrDescendant(of: path) {
                state.files[key] = nil
            }
        }
    }

    /// ファイルの今の中身。なければ nil
    func data(at path: String) -> Data? {
        state.withLock { $0.files[WorkspacePath(path)!] }
    }

    /// ファイルの今のスタンプ。なければ nil
    func currentStamp(of path: String) -> FileStamp? {
        state.withLock { state in Self.stamp(of: WorkspacePath(path)!, in: state) }
    }

    private static func stamp(of path: WorkspacePath, in state: State) -> FileStamp? {
        state.files[path].map {
            FileStamp(modificationSeconds: state.modificationSeconds[path] ?? 1, modificationNanoseconds: 0, size: Int64($0.count))
        }
    }

    /// 書き込みを失敗させる（前提の確認より後、書く前に投げる）
    func setWriteFailure(_ error: WorkspaceError?, for path: String) {
        state.withLock { $0.writeFailures[WorkspacePath(path)!] = error }
    }

    /// 書き込み（呼ばれた順。失敗したものを除く）
    var writes: [Write] { state.withLock { $0.writes } }

    /// `path` の書き込みを、`releaseWrites(_:)` まで止める（前提を確かめる前に止まる）
    func holdWrites(_ path: String) {
        _ = state.withLock { $0.heldWrites.insert(WorkspacePath(path)!) }
    }

    /// 止めていた書き込みを進め、以後は止めない
    func releaseWrites(_ path: String) {
        let path = WorkspacePath(path)!
        let waiters = state.withLock { state in
            state.heldWrites.remove(path)
            return state.writeWaiters.removeValue(forKey: path) ?? []
        }
        waiters.forEach { $0.resume() }
    }

    /// 止めている `path` の書き込みに呼び出しが届くまで待つ
    func waitUntilWriteHeld(_ path: String) async {
        let path = WorkspacePath(path)!
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state in
                if state.writeWaiters[path]?.isEmpty == false { return true }
                state.writeArrivalWaiters.append((path, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// 読み込みを失敗させる
    func setFailure(_ error: WorkspaceError?, for path: String) {
        state.withLock { $0.failures[WorkspacePath(path)!] = error }
    }

    /// スタンプの問い合わせを失敗させる
    func setStampFailure(_ error: WorkspaceError?, for path: String) {
        state.withLock { $0.stampFailures[WorkspacePath(path)!] = error }
    }

    /// 読み込んだパス（呼ばれた順）
    var reads: [WorkspacePath] { state.withLock { $0.reads } }
    /// スタンプを問い合わせたパス（呼ばれた順）
    var stamps: [WorkspacePath] { state.withLock { $0.stamps } }

    /// `path` の読み込みを、`release(_:)` まで止める
    func hold(_ path: String) {
        _ = state.withLock { $0.held.insert(WorkspacePath(path)!) }
    }

    /// 止めていた読み込みを進め、以後は止めない
    func release(_ path: String) {
        let path = WorkspacePath(path)!
        let waiters = state.withLock { state in
            state.held.remove(path)
            return state.waiters.removeValue(forKey: path) ?? []
        }
        waiters.forEach { $0.resume() }
    }

    /// 止めている `path` の読み込みに呼び出しが届くまで待つ
    func waitUntilHeld(_ path: String) async {
        let path = WorkspacePath(path)!
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state in
                if state.waiters[path]?.isEmpty == false { return true }
                state.arrivalWaiters.append((path, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    // MARK: - FileContentAccessing

    func readFile(at path: WorkspacePath, maxSize: Int64) async throws -> FileContents {
        let mustWait = state.withLock { state in
            state.reads.append(path)
            return state.held.contains(path)
        }
        if mustWait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let (proceed, arrived) = state.withLock { state in
                    let arrived = state.arrivalWaiters.filter { $0.path == path }
                    state.arrivalWaiters.removeAll { $0.path == path }
                    if state.held.contains(path) {
                        state.waiters[path, default: []].append(continuation)
                        return (false, arrived)
                    }
                    return (true, arrived)
                }
                arrived.forEach { $0.continuation.resume() }
                if proceed { continuation.resume() }
            }
        }
        // 止めている間に中身が変わったら、変わった後の中身を返す。キャンセルは呼び出し側が確かめる
        let result: Result<FileContents, WorkspaceError> = state.withLock { state in
            if let failure = state.failures[path] { return .failure(failure) }
            guard let data = state.files[path], let stamp = Self.stamp(of: path, in: state) else { return .failure(.itemNotFound(path)) }
            return .success(FileContents(data: data, stamp: stamp))
        }
        let contents = try result.get()
        guard Int64(contents.data.count) <= maxSize else { throw WorkspaceError.fileTooLarge(path, size: Int64(contents.data.count)) }
        return contents
    }

    func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp {
        let mustWait = state.withLock { $0.heldWrites.contains(path) }
        if mustWait {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let (proceed, arrived) = state.withLock { state in
                    let arrived = state.writeArrivalWaiters.filter { $0.path == path }
                    state.writeArrivalWaiters.removeAll { $0.path == path }
                    if state.heldWrites.contains(path) {
                        state.writeWaiters[path, default: []].append(continuation)
                        return (false, arrived)
                    }
                    return (true, arrived)
                }
                arrived.forEach { $0.continuation.resume() }
                if proceed { continuation.resume() }
            }
        }
        let result: Result<FileStamp, WorkspaceError> = state.withLock { state in
            let current = Self.stamp(of: path, in: state)
            switch precondition {
            case .none:
                break
            case .absent:
                if current != nil { return .failure(.itemExists(path)) }
            case .unchanged(let expected):
                guard let current else { return .failure(.itemNotFound(path)) }
                if current != expected { return .failure(.modifiedOnDisk(path)) }
            }
            if let failure = state.writeFailures[path] { return .failure(failure) }
            state.files[path] = data
            state.modificationSeconds[path] = state.nextWriteSeconds
            state.nextWriteSeconds += 1
            state.writes.append(Write(path: path, data: data, precondition: precondition))
            return .success(Self.stamp(of: path, in: state)!)
        }
        return try result.get()
    }

    func readSymbolicLink(at path: WorkspacePath) async throws -> Data? {
        let result: Result<Data?, WorkspaceError> = state.withLock { state in
            if let link = state.symbolicLinks[path] { return .success(link) }
            return state.files[path] == nil ? .failure(.itemNotFound(path)) : .success(nil)
        }
        return try result.get()
    }

    func stamp(at path: WorkspacePath) async throws -> FileStamp? {
        let result: Result<FileStamp?, WorkspaceError> = state.withLock { state in
            state.stamps.append(path)
            if let failure = state.stampFailures[path] { return .failure(failure) }
            return .success(Self.stamp(of: path, in: state))
        }
        return try result.get()
    }
}

/// `FakeTextBuffer` で文書を作る（アプリの `TextStorageBuffer.makeDocument` の代わり）。作った回数を数える
@MainActor
final class FakeTextDocumentFactory {
    private(set) var madeTexts: [String] = []

    var make: TextDocumentFactory {
        { [self] decoded, fingerprint in
            madeTexts.append(decoded.text)
            let buffer = FakeTextBuffer(decoded.text)
            let document = TextDocument(decoded: decoded, diskFingerprint: fingerprint, buffer: buffer)
            buffer.document = document
            return document
        }
    }
}
