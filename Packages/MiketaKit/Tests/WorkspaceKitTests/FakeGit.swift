import Foundation
import GitKit
import Synchronization
import WorkspaceKit

/// テスト用の Git の口（T34）。開いた回数を数え、結果を差し替えられる。開く処理を止めておける
final class FakeGitOpener: Sendable {
    enum Outcome: Sendable {
        case repository(RepositoryLocation)
        case notRepository
        case failure(FakeGitError)
    }

    private struct State {
        var outcome: Outcome = .notRepository
        var openCount = 0
        var isHeld = false
        var heldOpens: [CheckedContinuation<Void, Never>] = []
        var countWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())
    /// 開いたときに返す `GitClient`
    let client = FakeGitClient()

    /// 開いた回数
    var openCount: Int { state.withLock { $0.openCount } }

    func setOutcome(_ outcome: Outcome) {
        state.withLock { $0.outcome = outcome }
    }

    /// 以後の開く処理を、`releaseOpens()` まで止める
    func holdOpens() {
        state.withLock { $0.isHeld = true }
    }

    /// 止めている開く処理を進め、以後は止めない
    func releaseOpens() {
        let held = state.withLock { state in
            state.isHeld = false
            defer { state.heldOpens = [] }
            return state.heldOpens
        }
        held.forEach { $0.resume() }
    }

    /// 開いた回数が `count` に達するまで待つ
    func waitForOpens(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state in
                if state.openCount >= count { return true }
                state.countWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// 結果は呼んだ時点の設定で決める。止めていれば、その後で返す（キャンセルは見ない）
    func open() async throws -> GitRepositoryAvailability {
        let (outcome, isHeld, ready) = state.withLock { state in
            state.openCount += 1
            let ready = state.countWaiters.filter { $0.count <= state.openCount }
            state.countWaiters.removeAll { $0.count <= state.openCount }
            return (state.outcome, state.isHeld, ready)
        }
        ready.forEach { $0.continuation.resume() }
        if isHeld {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if !state.isHeld { return true }
                    state.heldOpens.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        switch outcome {
        case .repository(let location):
            return .repository(client, location)
        case .notRepository:
            return .notRepository
        case .failure(let error):
            throw error
        }
    }
}

/// テスト用の `GitClient`。状態の読み取りの回数を数え、呼ばれた順に止めておける
final class FakeGitClient: GitClient {
    private struct State {
        var status = FakeGit.status(branch: "main")
        var failure: FakeGitError?
        var statusCount = 0
        var isHeld = false
        /// 止めている呼び出し。キーは何回目の呼び出しか（1 から）
        var held: [Int: CheckedContinuation<Void, Never>] = [:]
        var released: Set<Int> = []
        var countWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var otherCalls = 0
        /// 呼んだ Task がキャンセルされないまま返した読み取りの数
        var uncancelledCount = 0
    }

    private let state = Mutex(State())

    /// 状態を読んだ回数
    var statusCount: Int { state.withLock { $0.statusCount } }
    /// 呼んだ Task がキャンセルされないまま返した読み取りの数
    var uncancelledCount: Int { state.withLock { $0.uncancelledCount } }
    /// 状態の読み取り以外を呼んだ回数
    var otherCallCount: Int { state.withLock { $0.otherCalls } }

    /// 以後の読み取りが返す状態
    func setStatus(_ status: RepositoryStatus) {
        state.withLock { $0.status = status }
    }

    /// 以後の読み取りを失敗させる。nil で戻す
    func setFailure(_ failure: FakeGitError?) {
        state.withLock { $0.failure = failure }
    }

    /// 以後の読み取りを、`release(call:)` まで止める
    func hold() {
        state.withLock { $0.isHeld = true }
    }

    /// `call` 回目の読み取りを進める（まだ届いていなければ、届いたときに進める）
    func release(call: Int) {
        let continuation = state.withLock { state in
            state.released.insert(call)
            return state.held.removeValue(forKey: call)
        }
        continuation?.resume()
    }

    /// 読み取りの回数が `count` に達するまで待つ
    func waitForStatusCalls(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state in
                if state.statusCount >= count { return true }
                state.countWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// 結果は呼んだ時点の設定で決める。止めていれば、進めた後で返す（キャンセルは見ない。古い結果を返す git の代わり）
    func status(includeIgnored: Bool) async throws -> RepositoryStatus {
        let (call, status, failure, isHeld, ready) = state.withLock { state in
            state.statusCount += 1
            let ready = state.countWaiters.filter { $0.count <= state.statusCount }
            state.countWaiters.removeAll { $0.count <= state.statusCount }
            return (state.statusCount, state.status, state.failure, state.isHeld, ready)
        }
        ready.forEach { $0.continuation.resume() }
        if isHeld {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if state.released.contains(call) { return true }
                    state.held[call] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        if !Task.isCancelled {
            state.withLock { $0.uncancelledCount += 1 }
        }
        if let failure { throw failure }
        return status
    }

    func readBlob(_ source: BlobSource, path: RepoPath, form: BlobForm) async throws -> Data? {
        state.withLock { $0.otherCalls += 1 }
        return nil
    }

    func listFiles() async throws -> [RepoPath] {
        state.withLock { $0.otherCalls += 1 }
        return []
    }
}

struct FakeGitError: Error, Hashable {
    var name: String
}

enum FakeGit {
    static func status(branch: String) -> RepositoryStatus {
        RepositoryStatus(branch: BranchStatus(head: .branch(branch), commit: nil), entries: [])
    }

    static func location(workTree: String) -> RepositoryLocation {
        let workTree = URL(filePath: workTree, directoryHint: .isDirectory)
        let gitDirectory = workTree.appending(path: ".git", directoryHint: .isDirectory)
        return RepositoryLocation(workTree: workTree, gitDirectory: gitDirectory, commonGitDirectory: gitDirectory)
    }
}
