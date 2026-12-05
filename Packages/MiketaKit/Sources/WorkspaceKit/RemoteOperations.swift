import Foundation
import GitKit
import Observation
import os

/// リモート操作の種類（T48。設計 2.3 の「ブランチピッカーとリモート操作」）
public enum RemoteOperationKind: Sendable, Hashable {
    case fetch
    case pull
    case push
}

/// ツールバーと「ソース管理」のメニューのコマンド（T48）
public enum SourceControlCommand: Sendable, Hashable, CaseIterable {
    case fetch
    case pull
    case push
    case forcePush
    case switchBranch
    case createBranch
}

/// コマンドを実行できない理由（T48）
public enum SourceControlBlocker: Sendable, Hashable {
    /// 信頼済みで読み込み済みでない
    case unavailable
    /// リモート操作の最中
    case busy
    /// リモートがない
    case noRemote
    /// 上流がない（pull）
    case noUpstream
    /// 上流の参照が消えた（pull）
    case upstreamGone
    /// ブランチにいない
    case detachedHead
    /// 最初のコミットの前（ブランチの作成）
    case noCommit
}

/// リモート操作の結果（T48）
public enum RemoteOutcome: Sendable, Hashable {
    case completed
    /// pull が競合で止まり、その操作が進行中になった
    case stopped(InProgressOperation)
    /// 利用者がやめた（中止、選ぶシートや確認でのキャンセル、拒否の知らせで強制プッシュを選ばなかった）
    case cancelled
}

/// リモート操作を始められない（T48）
public enum RemoteOperationError: Error, Sendable, Hashable {
    /// ほかのリモート操作の最中
    case busy
    /// プッシュ先を決められない（リモートがない、detached HEAD）
    case cannotPush(PushDestination)
}

/// 新しいブランチの名前の問題（T48）
public enum BranchNameProblem: Sendable, Hashable {
    /// 空（空白だけを含む）
    case empty
    /// ブランチの名前として使えない（`check-ref-format --branch`）
    case invalid
    /// 同じ名前のローカルのブランチがある
    case exists
}

/// リモート操作の途中で利用者に尋ねること（T48）。アプリはシートを出す閉包を、テストは結果を決めた閉包を渡す。既定はすべて断る
public struct RemotePrompts: Sendable {
    /// 上流がなく既定のリモートを決められないときに、プッシュ先のリモートを選ばせる（K11）。nil はキャンセル
    public var chooseRemote: @MainActor @Sendable ([String]) async -> String?
    /// 強制プッシュ（force-with-lease）してよいかを確かめる。いつも出す（GIT-06、K7）
    public var confirmForcePush: @MainActor @Sendable (PushRequest) async -> Bool
    /// プッシュが non-fast-forward で拒否されたことを知らせる。強制プッシュを選んだら true
    public var offerForcePush: @MainActor @Sendable (PushRequest, any Error) async -> Bool

    public init(
        chooseRemote: @escaping @MainActor @Sendable ([String]) async -> String? = { _ in nil },
        confirmForcePush: @escaping @MainActor @Sendable (PushRequest) async -> Bool = { _ in false },
        offerForcePush: @escaping @MainActor @Sendable (PushRequest, any Error) async -> Bool = { _, _ in false }
    ) {
        self.chooseRemote = chooseRemote
        self.confirmForcePush = confirmForcePush
        self.offerForcePush = offerForcePush
    }
}

/// 進行中の操作（マージ、リベース、チェリーピック、revert）の様子（T49。設計 2.3 の「進行中の操作のバナー」。仕様 GIT-09）
public struct InProgressOperationStatus: Sendable, Hashable {
    public var operation: InProgressOperation
    /// 解決していない競合のファイルの数
    public var conflictCount: Int

    public init(operation: InProgressOperation, conflictCount: Int) {
        self.operation = operation
        self.conflictCount = conflictCount
    }

    /// 状態から作る。進行中の操作がなければ nil
    public init?(_ status: RepositoryStatus) {
        guard let operation = status.inProgressOperation else { return nil }
        self.operation = operation
        conflictCount = status.entries.count(where: { if case .conflict = $0 { true } else { false } })
    }
}

/// 進行中の操作を続行・中止・スキップできない理由（T49）
public enum OperationControlBlocker: Sendable, Hashable {
    /// 読み込み済みでない、進行中の操作がない、その操作では使えない指示（マージの続行はコミットで行う。K12）
    case unavailable
    /// ほかの Git の操作（リモート操作、ブランチの切り替え、続行・中止・スキップ）の最中
    case busy
    /// 解決していない競合が残っている（続行だけ。git が断るため）
    case unresolvedConflicts
}

/// fetch・pull・push とブランチの切り替え・作成のモデル（T48。設計 2.3 の「ブランチピッカーとリモート操作」。
/// 仕様 GIT-05、GIT-06、GIT-07、GIT-08、計画 2 の K11）。
/// 進行中の操作の続行・中止・スキップ（T49。仕様 GIT-09）も、ほかの操作と重ならないようにこのモデルを通す。
///
/// `WorkspaceSession` が `remote` として持つ。ツールバー、「ソース管理」のメニュー、コミットしてプッシュ、進行中の操作のバナーは、
/// どれもこのモデルを通す。同時に走るリモート操作は高々 1 つ
@MainActor
@Observable
public final class RemoteOperations {
    /// 実行中のリモート操作
    public enum Activity: Sendable, Equatable {
        case idle
        /// 種類と、最後に届いた進捗
        case running(RemoteOperationKind, RemoteProgress?)
        /// ブランチの切り替えか作成の最中。コミットとほかの操作を不可にする（コミットが切り替えの後ろに並ばないように）
        case changingBranch
        /// 進行中の操作の続行・中止・スキップの最中（T49）。コミットとほかの操作を不可にする
        case controllingOperation(OperationAction)
    }

    public private(set) var activity: Activity = .idle
    /// ローカルとリモートのブランチ。読み込み済みでなければ空
    public private(set) var refs: [Ref] = []
    /// リモートの名前。まだ読んでいなければ nil
    public private(set) var remotes: [String]?

    @ObservationIgnored private let repository: RepositoryModel
    @ObservationIgnored private var observation: Task<Void, Never>?
    /// 実行中のリモート操作の Task。`cancel()` で止める
    @ObservationIgnored private var runningTask: Task<RemoteOutcome, any Error>?
    /// 読み直しの世代。結果は、最後に始めた読み直しのものだけを当てる
    @ObservationIgnored private var refsGeneration = 0
    @ObservationIgnored private var lastBranch: BranchStatus?
    @ObservationIgnored private var isStopped = false

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.remote")

    public init(repository: RepositoryModel) {
        self.repository = repository
    }

    isolated deinit {
        observation?.cancel()
        runningTask?.cancel()
    }

    private var status: RepositoryStatus? {
        if case .loaded(let snapshot) = repository.state { snapshot.status } else { nil }
    }

    // MARK: - 購読

    /// リポジトリの状態の購読を始める。ブランチの見出しが変わるたびに、ブランチの一覧とリモートを読み直す。
    /// 2 回目からと、`stop()` の後は何もしない
    public func start() {
        guard observation == nil, !isStopped else { return }
        let repository = repository
        let observations = Observations { () -> BranchStatus? in
            if case .loaded(let snapshot) = repository.state { snapshot.status.branch } else { nil }
        }
        observation = Task { [weak self] in
            for await branch in observations {
                guard let self, !Task.isCancelled else { return }
                self.branchDidChange(branch)
            }
        }
    }

    /// 止める。実行中のリモート操作をキャンセルする。以後は読み直さない
    public func stop() {
        isStopped = true
        observation?.cancel()
        observation = nil
        runningTask?.cancel()
        refsGeneration += 1
    }

    private func branchDidChange(_ branch: BranchStatus?) {
        guard branch != lastBranch else { return }
        lastBranch = branch
        guard branch != nil else {
            refsGeneration += 1
            refs = []
            remotes = nil
            return
        }
        Task { await refreshRefs() }
    }

    /// ブランチの一覧とリモートの名前を読み直す。読み込み済みでなければ何もしない。失敗したら前の値を残す
    public func refreshRefs() async {
        guard !isStopped, status != nil else { return }
        refsGeneration += 1
        let generation = refsGeneration
        do {
            async let refs = repository.branches()
            async let remotes = repository.remotes()
            let result = try await (refs, remotes)
            guard generation == refsGeneration, status != nil else { return }
            self.refs = result.0
            self.remotes = result.1
        } catch {
            guard !(error is CancellationError) else { return }
            Self.logger.error("Could not read the branches: \(String(describing: error), privacy: .private)")
        }
    }

    // MARK: - 可否

    /// コマンドを実行できない理由。nil なら実行できる
    public func blocker(for command: SourceControlCommand) -> SourceControlBlocker? {
        guard let status else { return .unavailable }
        guard activity == .idle else { return .busy }
        let branch = status.branch
        let isDetached = branch.head == .detached
        let hasNoRemote = remotes?.isEmpty == true
        switch command {
        case .fetch:
            return hasNoRemote ? .noRemote : nil
        case .pull:
            if isDetached { return .detachedHead }
            if branch.upstream == nil { return .noUpstream }
            if branch.upstreamGone { return .upstreamGone }
            return nil
        case .push, .forcePush:
            if isDetached { return .detachedHead }
            return hasNoRemote ? .noRemote : nil
        case .switchBranch:
            return nil
        case .createBranch:
            return branch.commit == nil ? .noCommit : nil
        }
    }

    // MARK: - リモート操作

    /// すべてのリモートから取ってくる
    public func fetch() async throws -> RemoteOutcome {
        try await run(.fetch, onProgress: nil) { try self.repository.fetch() }
    }

    /// 上流から取り込む。競合で止まったら `.stopped` を返す
    public func pull() async throws -> RemoteOutcome {
        try await run(.pull, onProgress: nil) { try self.repository.pull() }
    }

    /// 現在のブランチをプッシュする。プッシュ先は `pushRequest(prompts:)` で決める
    /// - Throws: `RemoteOperationError`（`busy`、`cannotPush`）、git の失敗
    public func push(force: Bool, prompts: RemotePrompts) async throws -> RemoteOutcome {
        guard activity == .idle else { throw RemoteOperationError.busy }
        guard let request = try await pushRequest(prompts: prompts) else { return .cancelled }
        return try await push(request, force: force, prompts: prompts)
    }

    /// 現在のブランチのプッシュ先を決める（K11）。上流がなく既定のリモートを決められなければ選ばせる。
    /// - Returns: 選ぶシートでキャンセルしたら nil
    /// - Throws: リモートがない、detached HEAD なら `RemoteOperationError.cannotPush`。読み込み済みでなければ `RepositoryError.notAvailable`
    public func pushRequest(prompts: RemotePrompts) async throws -> PushRequest? {
        guard let status else { throw RepositoryError.notAvailable }
        let remotes = try await repository.remotes()
        switch PushDestination.resolve(branch: status.branch, remotes: remotes) {
        case .request(let request):
            return request
        case .chooseRemote(let remotes):
            guard case .branch(let branch) = status.branch.head, let remote = await prompts.chooseRemote(remotes) else { return nil }
            return PushRequest(remote: remote, branch: branch, setsUpstream: true)
        case let destination:
            throw RemoteOperationError.cannotPush(destination)
        }
    }

    /// `request` をプッシュする。
    ///
    /// `force` なら、リモート追跡ブランチの値を期待する force-with-lease にし、実行の前に必ず確かめる（断られたら `.cancelled`）。
    /// non-fast-forward で拒否されたら、`prompts.offerForcePush` で知らせ、強制プッシュを選べば確かめてから強制プッシュする。
    /// 選ばなければ `.cancelled`（知らせは済んでいる）
    public func push(
        _ request: PushRequest,
        force: Bool = false,
        prompts: RemotePrompts,
        onProgress: (@MainActor @Sendable (RemoteProgress) -> Void)? = nil
    ) async throws -> RemoteOutcome {
        guard activity == .idle else { throw RemoteOperationError.busy }
        var request = request
        if force {
            request.force = .withLease(expected: try await leaseTarget(for: request))
            guard await prompts.confirmForcePush(request) else { return .cancelled }
        } else {
            request.force = .none
        }
        do {
            return try await run(.push, onProgress: onProgress) { [request] in try self.repository.push(request) }
        } catch where !force && Self.isNonFastForward(error) {
            guard await prompts.offerForcePush(request, error) else { return .cancelled }
            return try await push(request, force: true, prompts: prompts, onProgress: onProgress)
        }
    }

    /// 実行中のリモート操作を止める（git が止まる）。操作は `.cancelled` を返す
    public func cancel() {
        runningTask?.cancel()
    }

    /// force-with-lease の期待。実行の直前に読んだリモート追跡ブランチの値（なければ nil。相手のブランチがないこと）
    private func leaseTarget(for request: PushRequest) async throws -> ObjectID? {
        let name = "refs/remotes/\(request.remote)/\(request.remoteBranch ?? request.branch)"
        return try await repository.branches().first { $0.name == name }?.target
    }

    private static func isNonFastForward(_ error: any Error) -> Bool {
        (error as? any RemoteFailureReporting)?.remoteFailure == .pushRejected(.nonFastForward)
    }

    /// ストリームをこのモデルの Task で消費する。呼んだ Task のキャンセルと `cancel()` のどちらでも止まり、`.cancelled` を返す
    private func run(
        _ kind: RemoteOperationKind,
        onProgress: (@MainActor @Sendable (RemoteProgress) -> Void)?,
        makeStream: () throws -> AsyncThrowingStream<RemoteEvent, any Error>
    ) async throws -> RemoteOutcome {
        guard activity == .idle else { throw RemoteOperationError.busy }
        let stream = try makeStream()
        activity = .running(kind, nil)
        let task = Task { [weak self] () throws -> RemoteOutcome in
            var outcome = RemoteOutcome.completed
            for try await event in stream {
                switch event {
                case .progress(let progress):
                    self?.activity = .running(kind, progress)
                    onProgress?(progress)
                case .stopped(let operation):
                    outcome = .stopped(operation)
                }
            }
            try Task.checkCancellation()
            return outcome
        }
        runningTask = task
        defer {
            activity = .idle
            runningTask = nil
            Task { await refreshRefs() }
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            if task.isCancelled || error is CancellationError { return .cancelled }
            throw error
        }
    }

    // MARK: - ブランチ

    /// ブランチを切り替える。リモートにだけある名前なら、追跡するブランチを作って切り替える（T38）
    public func switchBranch(_ name: String) async throws {
        guard blocker(for: .switchBranch) == nil else { throw RemoteOperationError.busy }
        activity = .changingBranch
        defer { activity = .idle }
        try await repository.switchBranch(name)
        await refreshRefs()
    }

    /// HEAD からブランチを作って切り替える
    public func createBranch(_ name: String) async throws {
        guard blocker(for: .createBranch) == nil else { throw RemoteOperationError.busy }
        activity = .changingBranch
        defer { activity = .idle }
        try await repository.createBranch(name, switchingTo: true)
        await refreshRefs()
    }

    // MARK: - 進行中の操作（T49。仕様 GIT-09）

    /// 進行中の操作の様子。読み込み済みでないか、進行中の操作がなければ nil
    public var inProgressOperation: InProgressOperationStatus? {
        status.flatMap(InProgressOperationStatus.init)
    }

    /// 進行中の操作に `action` を指示できない理由。nil なら `control(_:)` を呼べる。
    /// マージの続行は、コミットの入力欄からコミットして行うので（K12）、ここでは `.unavailable` になる
    public func blocker(for action: OperationAction) -> OperationControlBlocker? {
        guard let operation = inProgressOperation, operation.operation.supportedActions.contains(action) else { return .unavailable }
        guard activity == .idle else { return .busy }
        if action == .continue, operation.conflictCount > 0 { return .unresolvedConflicts }
        return nil
    }

    /// 進行中の操作を続行・中止・スキップする。終わったら状態を読み直す（`RepositoryModel.control`）。
    /// 最中は `activity` を `.controllingOperation` にし、コミットとほかの操作を不可にする
    /// - Throws: `blocker(for:)` が nil でなければ、最中なら `RemoteOperationError.busy`、それ以外は `RepositoryError.notAvailable`。
    ///   git の失敗（解決していない競合など）は `GitError` をそのまま投げる
    @discardableResult
    public func control(_ action: OperationAction) async throws -> OperationOutcome {
        switch blocker(for: action) {
        case nil: break
        case .busy: throw RemoteOperationError.busy
        case .unavailable, .unresolvedConflicts: throw RepositoryError.notAvailable
        }
        guard let operation = inProgressOperation?.operation else { throw RepositoryError.notAvailable }
        activity = .controllingOperation(action)
        defer { activity = .idle }
        return try await repository.control(operation, action)
    }

    /// 新しいブランチの名前を確かめる。nil なら作れる
    public func validateNewBranchName(_ name: String) async throws -> BranchNameProblem? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        guard try await repository.isValidBranchName(name) else { return .invalid }
        let refs = try await repository.branches()
        return refs.contains { $0.name == "refs/heads/\(name)" } ? .exists : nil
    }
}

/// ブランチピッカーの中身（T48。設計 2.3 の「ブランチピッカーとリモート操作」。仕様 GIT-05）
public struct BranchMenu: Sendable, Equatable {
    /// ローカルのブランチ
    public struct Local: Sendable, Hashable {
        public var name: String
        public var isCurrent: Bool

        public init(name: String, isCurrent: Bool) {
            self.name = name
            self.isCurrent = isCurrent
        }
    }

    /// リモートにだけあるブランチ
    public struct Remote: Sendable, Hashable {
        /// 出す名前（`origin/topic`）
        public var displayName: String
        /// 切り替えに渡す名前（`topic`）
        public var branchName: String

        public init(displayName: String, branchName: String) {
            self.displayName = displayName
            self.branchName = branchName
        }
    }

    /// detached ならそのコミット（最初のコミットの前の detached は nil）
    public var detachedCommit: ObjectID?
    public var isDetached: Bool
    public var locals: [Local]
    public var remotes: [Remote]

    public init(isDetached: Bool = false, detachedCommit: ObjectID? = nil, locals: [Local], remotes: [Remote]) {
        self.isDetached = isDetached
        self.detachedCommit = detachedCommit
        self.locals = locals
        self.remotes = remotes
    }

    /// ブランチの見出しと参照から作る。
    ///
    /// ローカルのブランチは名前順で、現在のブランチに印を付ける（`refs` にまだなくても、見出しのブランチは出す）。
    /// リモートのブランチは、同じ名前のローカルのブランチがなく、1 つのリモートにだけある名前を出す。シンボリックな参照は出さない。
    /// リモートの名前は `remotes` と照らして最も長く一致するもので分ける（nil なら最初の `/` で分ける）
    public static func make(branch: BranchStatus, refs: [Ref], remotes: [String]?) -> BranchMenu {
        let current: String? = if case .branch(let name) = branch.head { name } else { nil }
        var localNames = Set(refs.compactMap { ref -> String? in
            guard ref.name.hasPrefix(localPrefix) else { return nil }
            return String(ref.name.dropFirst(localPrefix.count))
        })
        if let current {
            localNames.insert(current)
        }
        let locals = localNames.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Local(name: $0, isCurrent: $0 == current) }

        var candidates: [String: [String]] = [:]
        for ref in refs where ref.name.hasPrefix(remotePrefix) && ref.symbolicTarget == nil {
            let displayName = String(ref.name.dropFirst(remotePrefix.count))
            guard let branchName = remoteBranchName(of: displayName, remotes: remotes), !localNames.contains(branchName) else { continue }
            candidates[branchName, default: []].append(displayName)
        }
        let remoteItems = candidates.compactMap { name, displayNames in
            displayNames.count == 1 ? Remote(displayName: displayNames[0], branchName: name) : nil
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }

        let isDetached = branch.head == .detached
        return BranchMenu(isDetached: isDetached, detachedCommit: isDetached ? branch.commit : nil, locals: locals, remotes: remoteItems)
    }

    private static let localPrefix = "refs/heads/"
    private static let remotePrefix = "refs/remotes/"

    /// `origin/feature/x` からリモートの名前を除いたブランチ名。分けられなければ nil
    private static func remoteBranchName(of displayName: String, remotes: [String]?) -> String? {
        if let remotes {
            let remote = remotes.filter { displayName.hasPrefix($0 + "/") && displayName.count > $0.count + 1 }.max { $0.count < $1.count }
            return remote.map { String(displayName.dropFirst($0.count + 1)) }
        }
        guard let slash = displayName.firstIndex(of: "/") else { return nil }
        let name = displayName[displayName.index(after: slash)...]
        return name.isEmpty ? nil : String(name)
    }
}
