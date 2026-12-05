import DiffCore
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
        var initializeCount = 0
        var initializeFailure: FakeGitError?
        var initializedLocation = FakeGit.location(workTree: "/private/tmp/Example")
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

    /// `initialize()` を呼んだ回数（T37）
    var initializeCount: Int { state.withLock { $0.initializeCount } }

    /// `git init` の代わり。以後は `initializedLocation` のリポジトリとして開く。`initializeFailure` があれば投げる
    func initialize() throws {
        try state.withLock {
            $0.initializeCount += 1
            if let failure = $0.initializeFailure { throw failure }
            $0.outcome = .repository($0.initializedLocation)
        }
    }

    /// 以後の `initialize()` を失敗させる。nil で戻す
    func setInitializeFailure(_ failure: FakeGitError?) {
        state.withLock { $0.initializeFailure = failure }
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
        /// 書き込みの記録（T35）
        var writes: [FakeGitWrite] = []
        var writeFailure: FakeGitError?
        var isWriteHeld = false
        var heldWrites: [CheckedContinuation<Void, Never>] = []
        var writeWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var lineEditingSupport: LineEditingSupport = .supported
        /// `checkIndexEntry(_:expected:)` の呼び出し（T46）
        var indexChecks: [FakeIndexCheck] = []
        /// 照合で食い違ったことにするパス（T46）
        var changedIndexPaths: Set<RepoPath> = []
        var recordFailure: FakeGitError?
        /// pull が流す停止（T39）
        var pullStop: InProgressOperation?
        /// 消費をやめられたリモートのストリームの数（T39）
        var remoteTerminations = 0
        /// `listFiles()` が返す一覧と、呼ばれた回数（T41）
        var listedFiles: [RepoPath] = []
        var listCount = 0
        /// `readBlob` が返す内容（T43）。出どころとパスで引く（形は問わない）
        var blobs: [String: Data] = [:]
        /// 作業ツリーの形（`BlobForm.workingTree`）で読んだときだけ返す内容。ないなら `blobs` を返す
        var filteredBlobs: [String: Data] = [:]
        /// `readBlob` を呼んだ引数（T43）
        var blobReads: [FakeBlobRead] = []
        /// `readWorkingTreeFile` が返す内容と、読んだパス（T55）
        var workingTreeFiles: [String: Data] = [:]
        var workingTreeReads: [String] = []
        /// `headCommitMessage()`、`mergeMessage()`、`remotes()` が返す値（T47）
        var headMessage: String? = "head message\n"
        var mergeMessage: String?
        var remotes = ["origin"]
        /// push だけを失敗させる（T47。コミットは成功させる）
        var pushFailure: FakeGitError?
        /// push を `releasePush()` まで止める（T47）
        var isPushHeld = false
        var heldPush: CheckedContinuation<Void, Never>?
        /// `branches()` が返す参照（T48）
        var refs = [Ref(name: "refs/heads/main", target: FakeGit.commit, isHead: true)]
        /// 強制でない push を non-fast-forward で断る（T48）
        var rejectsPush = false
    }

    private let state = Mutex(State())

    /// 状態を読んだ回数
    var statusCount: Int { state.withLock { $0.statusCount } }
    /// 呼んだ Task がキャンセルされないまま返した読み取りの数
    var uncancelledCount: Int { state.withLock { $0.uncancelledCount } }
    /// 状態の読み取り以外を呼んだ回数
    var otherCallCount: Int { state.withLock { $0.otherCalls } }

    /// `listFiles()` を呼んだ回数（T41。`otherCallCount` にも数える）
    var listCount: Int { state.withLock { $0.listCount } }

    /// 以後の `listFiles()` が返す一覧（T41）
    func setListedFiles(_ paths: [String]) {
        state.withLock { $0.listedFiles = paths.map(RepoPath.init) }
    }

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
        state.withLock {
            $0.otherCalls += 1
            $0.blobReads.append(FakeBlobRead(source: source, path: path.string, form: form))
            let key = Self.blobKey(source, path.string)
            if form == .workingTree, let filtered = $0.filteredBlobs[key] { return filtered }
            return $0.blobs[key]
        }
    }

    func readWorkingTreeFile(_ path: RepoPath, maxSize: Int64) async throws -> Data? {
        state.withLock {
            $0.otherCalls += 1
            $0.workingTreeReads.append(path.string)
            return $0.workingTreeFiles[path.string]
        }
    }

    /// 以後の `readWorkingTreeFile` が返す内容（T55）。nil で消す
    func setWorkingTreeFile(_ path: String, _ contents: String?) {
        state.withLock { $0.workingTreeFiles[path] = contents.map { Data($0.utf8) } }
    }

    /// `readWorkingTreeFile` で読んだパス（T55）
    var workingTreeReads: [String] { state.withLock { $0.workingTreeReads } }

    /// 作業ツリーの形で読んだときだけ返す内容（smudge のフィルタを通した内容の代わり）
    func setFilteredBlob(_ source: BlobSource, _ path: String, _ contents: String) {
        state.withLock { $0.filteredBlobs[Self.blobKey(source, path)] = Data(contents.utf8) }
    }

    /// 以後の `readBlob` が返す内容（T43）。nil で消す
    func setBlob(_ source: BlobSource, _ path: String, _ contents: String?) {
        setBlob(source, path, bytes: contents.map { Data($0.utf8) })
    }

    func setBlob(_ source: BlobSource, _ path: String, bytes: Data?) {
        state.withLock { $0.blobs[Self.blobKey(source, path)] = bytes }
    }

    /// `readBlob` を呼んだ引数（T43）
    var blobReads: [FakeBlobRead] { state.withLock { $0.blobReads } }

    private static func blobKey(_ source: BlobSource, _ path: String) -> String {
        "\(source)|\(path)"
    }

    func listFiles() async throws -> [RepoPath] {
        state.withLock {
            $0.otherCalls += 1
            $0.listCount += 1
            return $0.listedFiles
        }
    }

    // MARK: - 書き込み（T35）

    /// 呼ばれた書き込み。呼ばれた順
    var writes: [FakeGitWrite] { state.withLock { $0.writes } }

    /// 以後の書き込みを失敗させる。nil で戻す
    func setWriteFailure(_ failure: FakeGitError?) {
        state.withLock { $0.writeFailure = failure }
    }

    /// `lineEditingSupport(for:)` が返す値
    func setLineEditingSupport(_ support: LineEditingSupport) {
        state.withLock { $0.lineEditingSupport = support }
    }

    /// `checkIndexEntry(_:expected:)` の呼び出し
    var indexChecks: [FakeIndexCheck] { state.withLock { $0.indexChecks } }

    /// `checkIndexEntry(_:expected:)` が、このパスで `GitIndexError.indexChanged` を投げるようにする
    func setIndexChanged(_ path: RepoPath) {
        state.withLock { _ = $0.changedIndexPaths.insert(path) }
    }

    /// 以後の書き込みを、`releaseWrites()` まで止める
    func holdWrites() {
        state.withLock { $0.isWriteHeld = true }
    }

    /// 止めている書き込みを進め、以後は止めない
    func releaseWrites() {
        let held = state.withLock { state in
            state.isWriteHeld = false
            defer { state.heldWrites = [] }
            return state.heldWrites
        }
        held.forEach { $0.resume() }
    }

    /// 書き込みが `count` 回呼ばれるまで待つ
    func waitForWrites(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state in
                if state.writes.count >= count { return true }
                state.writeWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func stage(_ paths: [RepoPath]) async throws {
        try await write(.stage(paths))
    }

    func unstage(_ paths: [RepoPath]) async throws {
        try await write(.unstage(paths))
    }

    func lineEditingSupport(for path: RepoPath) async throws -> LineEditingSupport {
        state.withLock { state in
            state.otherCalls += 1
            return state.lineEditingSupport
        }
    }

    func writeIndexEntry(_ entry: IndexEdit.Result, path: RepoPath, expected: ObjectID?) async throws {
        try await write(.indexEntry(entry, path: path, expected: expected))
    }

    func discard(_ paths: [RepoPath]) async throws {
        try await write(.discard(paths))
    }

    func checkIndexEntry(_ path: RepoPath, expected: ObjectID?) async throws {
        let changed = state.withLock { state in
            state.indexChecks.append(FakeIndexCheck(path: path, expected: expected))
            return state.changedIndexPaths.contains(path)
        }
        if changed { throw GitIndexError.indexChanged(path) }
    }

    // MARK: - コミット（T37）

    func commit(_ request: CommitRequest) async throws -> ObjectID {
        try await write(.commit(request))
        return FakeGit.commit
    }

    func headCommitMessage() async throws -> String? {
        state.withLock {
            $0.otherCalls += 1
            return $0.headMessage
        }
    }

    func mergeMessage() async throws -> String? {
        state.withLock {
            $0.otherCalls += 1
            return $0.mergeMessage
        }
    }

    /// 以後の `headCommitMessage()` と `mergeMessage()` が返す値（T47）
    func setMessages(head: String?, merge: String?) {
        state.withLock {
            $0.headMessage = head
            $0.mergeMessage = merge
        }
    }

    func control(_ operation: InProgressOperation, _ action: OperationAction) async throws -> OperationOutcome {
        try await write(.control(operation, action))
        return .finished
    }

    // MARK: - ブランチ（T38）

    func branches() async throws -> [Ref] {
        state.withLock {
            $0.otherCalls += 1
            return $0.refs
        }
    }

    /// 以後の `branches()` が返す参照（T48）
    func setRefs(_ refs: [Ref]) {
        state.withLock { $0.refs = refs }
    }

    /// 以後の強制でない push を、non-fast-forward の拒否で失敗させる（T48）
    func setRejectsPush(_ rejects: Bool) {
        state.withLock { $0.rejectsPush = rejects }
    }

    func isValidBranchName(_ name: String) async throws -> Bool {
        state.withLock { $0.otherCalls += 1 }
        return !name.hasPrefix("-")
    }

    func switchBranch(_ name: String) async throws {
        try await write(.switchBranch(name))
    }

    func createBranch(_ name: String, switchingTo: Bool) async throws {
        try await write(.createBranch(name, switchingTo: switchingTo))
    }

    // MARK: - リモート（T39）

    /// 進捗として流す行
    static let progressLine = "Receiving objects:  50% (1/2)"

    /// pull が進捗の後に流す停止。nil なら流さない
    func setPullStop(_ operation: InProgressOperation?) {
        state.withLock { $0.pullStop = operation }
    }

    /// 消費をやめられた（キャンセルされた）リモートのストリームの数
    var remoteTerminations: Int { state.withLock { $0.remoteTerminations } }

    func remotes() async throws -> [String] {
        state.withLock {
            $0.otherCalls += 1
            return $0.remotes
        }
    }

    /// 以後の `remotes()` が返す名前（T47）
    func setRemotes(_ remotes: [String]) {
        state.withLock { $0.remotes = remotes }
    }

    /// 以後の push だけを失敗させる（T47）。nil で戻す
    func setPushFailure(_ failure: FakeGitError?) {
        state.withLock { $0.pushFailure = failure }
    }

    /// 以後の push を、進捗を流した後に `releasePush()` まで止める（T47）
    func holdPush() {
        state.withLock { $0.isPushHeld = true }
    }

    /// 止めている push を進め、以後は止めない
    func releasePush() {
        let held = state.withLock { state in
            state.isPushHeld = false
            defer { state.heldPush = nil }
            return state.heldPush
        }
        held?.resume()
    }

    func fetch() -> AsyncThrowingStream<RemoteEvent, any Error> {
        remoteStream(.fetch, stop: nil)
    }

    func pull() -> AsyncThrowingStream<RemoteEvent, any Error> {
        remoteStream(.pull, stop: state.withLock { $0.pullStop })
    }

    func push(_ request: PushRequest) -> AsyncThrowingStream<RemoteEvent, any Error> {
        remoteStream(.push(request), stop: nil)
    }

    /// 進捗を 1 行流し、書き込みとして残し（止めていれば待つ）、停止を流して終える
    private func remoteStream(_ operation: FakeGitWrite, stop: InProgressOperation?) -> AsyncThrowingStream<RemoteEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<RemoteEvent, any Error>.makeStream()
        continuation.onTermination = { [self] termination in
            if case .cancelled = termination {
                state.withLock { $0.remoteTerminations += 1 }
            }
        }
        Task {
            continuation.yield(.progress(RemoteProgress(parsing: Self.progressLine)!))
            do {
                if case .push = operation {
                    await holdPushIfNeeded()
                }
                try await write(operation)
                if case .push = operation, let failure = state.withLock({ $0.pushFailure }) {
                    throw failure
                }
                if case .push(let request) = operation, request.force == .none, state.withLock({ $0.rejectsPush }) {
                    throw FakeRemoteRejection()
                }
                if let stop {
                    continuation.yield(.stopped(stop))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return stream
    }

    /// push を止めていれば進めるまで待つ（T47）
    private func holdPushIfNeeded() async {
        if state.withLock({ $0.isPushHeld }) {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if !state.isPushHeld { return true }
                    state.heldPush = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }

    // MARK: - スナップショット（T36）

    /// 以後の記録を失敗させる。nil で戻す
    func setRecordFailure(_ failure: FakeGitError?) {
        state.withLock { $0.recordFailure = failure }
    }

    /// 記録を書き込みとして残し、決まった参照を返す
    func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot {
        try await write(.record(kind))
        if let failure = state.withLock({ $0.recordFailure }) { throw failure }
        return FakeGit.snapshot
    }

    /// 比較は使わない（ターンの比較は T62 で偽の SnapshotStore を使う）
    func changes(from start: Snapshot, to end: Snapshot) async throws -> [TreeChange] {
        []
    }

    func list(scope: SnapshotScope) async throws -> [Snapshot] {
        []
    }

    /// 記録し、止めていれば進めるまで待ち、設定した失敗を投げる（キャンセルは見ない）
    private func write(_ write: FakeGitWrite) async throws {
        let (isHeld, ready) = state.withLock { state in
            state.writes.append(write)
            let ready = state.writeWaiters.filter { $0.count <= state.writes.count }
            state.writeWaiters.removeAll { $0.count <= state.writes.count }
            return (state.isWriteHeld, ready)
        }
        ready.forEach { $0.continuation.resume() }
        if isHeld {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if !state.isWriteHeld { return true }
                    state.heldWrites.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        if let failure = state.withLock({ $0.writeFailure }) { throw failure }
    }
}

/// `FakeGitClient` が受けた書き込み
enum FakeGitWrite: Hashable {
    case stage([RepoPath])
    case unstage([RepoPath])
    case indexEntry(IndexEdit.Result, path: RepoPath, expected: ObjectID?)
    case discard([RepoPath])
    case record(SnapshotKind)
    case commit(CommitRequest)
    case control(InProgressOperation, OperationAction)
    case switchBranch(String)
    case createBranch(String, switchingTo: Bool)
    case fetch
    case pull
    case push(PushRequest)
}

struct FakeGitError: Error, Hashable {
    var name: String
}

/// non-fast-forward の拒否（T48。`GitError.remoteFailed` の代わり）
struct FakeRemoteRejection: RemoteFailureReporting, Hashable {
    var remoteFailure: RemoteFailure? { .pushRejected(.nonFastForward) }
}

/// `FakeGitClient.readBlob` の呼び出し（T43）
struct FakeBlobRead: Equatable {
    var source: BlobSource
    var path: String
    var form: BlobForm
}

enum FakeGit {
    /// `FakeGitClient.commit` が返すコミット
    static let commit = ObjectID(hex: String(repeating: "c", count: 40))!

    /// `FakeGitClient.record` が返すスナップショット
    static let snapshot = Snapshot(
        refName: "refs/miketa/main/local/000001-pre-discard",
        commit: ObjectID(hex: String(repeating: "a", count: 40))!,
        kind: .preDiscard,
        scope: .local,
        excluded: []
    )

    static func status(branch: String) -> RepositoryStatus {
        RepositoryStatus(branch: BranchStatus(head: .branch(branch), commit: nil), entries: [])
    }

    static func location(workTree: String) -> RepositoryLocation {
        let workTree = URL(filePath: workTree, directoryHint: .isDirectory)
        let gitDirectory = workTree.appending(path: ".git", directoryHint: .isDirectory)
        return RepositoryLocation(workTree: workTree, gitDirectory: gitDirectory, commonGitDirectory: gitDirectory)
    }
}

/// `checkIndexEntry(_:expected:)` の呼び出し（T46）
struct FakeIndexCheck: Hashable {
    var path: RepoPath
    var expected: ObjectID?
}
