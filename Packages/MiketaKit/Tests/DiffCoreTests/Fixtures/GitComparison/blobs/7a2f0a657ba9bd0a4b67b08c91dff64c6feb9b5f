import Foundation
import Synchronization
import WorkspaceKit

/// テスト用のメモリ上のファイルの内容（`FileContentAccessing`）。開いている文書の一覧のテストで使う。
///
/// 読み込みを記録し、指定したパスの読み込みを止めておける（`hold(_:)`、`release(_:)`）。
/// 偽物は呼び出し元の実行場所で動く（設計 3.5）。
final class FakeFileContents: FileContentAccessing {
    private struct State {
        var files: [WorkspacePath: Data] = [:]
        var failures: [WorkspacePath: WorkspaceError] = [:]
        var stampFailures: [WorkspacePath: WorkspaceError] = [:]
        var reads: [WorkspacePath] = []
        var stamps: [WorkspacePath] = []
        var held: Set<WorkspacePath> = []
        var waiters: [WorkspacePath: [CheckedContinuation<Void, Never>]] = [:]
        var arrivalWaiters: [(path: WorkspacePath, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    static let stamp = FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 0)

    func setFile(_ path: String, _ contents: String) {
        setFile(path, bytes: Array(contents.utf8))
    }

    func setFile(_ path: String, bytes: [UInt8]) {
        state.withLock { $0.files[WorkspacePath(path)!] = Data(bytes) }
    }

    func remove(_ path: String) {
        state.withLock { $0.files[WorkspacePath(path)!] = nil }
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
        let result: Result<Data, WorkspaceError> = state.withLock { state in
            if let failure = state.failures[path] { return .failure(failure) }
            guard let data = state.files[path] else { return .failure(.itemNotFound(path)) }
            return .success(data)
        }
        let data = try result.get()
        guard Int64(data.count) <= maxSize else { throw WorkspaceError.fileTooLarge(path, size: Int64(data.count)) }
        return FileContents(
            data: data,
            stamp: FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: Int64(data.count))
        )
    }

    func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp {
        throw WorkspaceError.permissionDenied(path)
    }

    func stamp(at path: WorkspacePath) async throws -> FileStamp? {
        let result: Result<FileStamp?, WorkspaceError> = state.withLock { state in
            state.stamps.append(path)
            if let failure = state.stampFailures[path] { return .failure(failure) }
            return .success(state.files[path].map {
                FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: Int64($0.count))
            })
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
