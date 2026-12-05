import DiffCore
import Foundation
import GitKit
import Observation
import os

/// リポジトリの状態（設計 2.5）
public enum RepositoryState: Sendable {
    /// 未確認。始める前と、信頼が未確認（`.undetermined`）の間
    case unchecked
    /// 制限モード（`.restricted`）。git を実行しない
    case restricted
    /// リポジトリでない（仕様 WS-06）
    case notRepository
    /// git が使えない、リポジトリを読めない。理由はホストのエラー（ローカルでは `GitError`）か `RepositoryError`
    case unavailable(any Error)
    /// 最初の読み込みの最中
    case loading
    /// 読み込み済み
    case loaded(RepositorySnapshot)
}

/// 読み込んだリポジトリ（設計 2.5）
public struct RepositorySnapshot: Sendable {
    public var location: RepositoryLocation
    public var mapping: RepositoryPathMapping
    /// 状態。無視したファイルも入れる（FT-03 の淡色）
    public var status: RepositoryStatus

    public init(location: RepositoryLocation, mapping: RepositoryPathMapping, status: RepositoryStatus) {
        self.location = location
        self.mapping = mapping
        self.status = status
    }
}

/// `RepositoryModel` が決めるエラー（設計 2.5）
public enum RepositoryError: Error, Sendable, Hashable {
    /// ワークスペースのルートが、検出した作業ツリーの外にある
    case workspaceOutsideWorkTree
    /// 書き込みを頼まれたが、信頼済みで開けているリポジトリがない
    case notAvailable
    /// 破棄の対象が、ワークスペースの外にある（ホストで扱えない。T36）
    case outsideWorkspace(RepoPath)
    /// 選択単位の破棄で、作業ツリーのファイルが差分を計算したときと違う（T36）
    case workingTreeChanged(RepoPath)
}

/// 破棄の項目（設計 2.5、5.3 の手順 6。仕様 GIT-03、DF-15。T36）
public enum DiscardItem: Sendable {
    /// 追跡中のファイル。作業ツリーをインデックスの内容へ戻す
    case trackedFile(RepoPath)
    /// 未追跡のファイル。ゴミ箱へ移す。`expected` が nil でなければ、移す直前にディスクと照合し、
    /// 違えば `RepositoryError.workingTreeChanged` を投げる（差分のタブが表示した内容。T46）
    case untrackedFile(RepoPath, expected: [UInt8]? = nil)
    /// 選択した行。`diff` は作業ツリー対インデックスで、新側はディスクのバイト列
    case lines(path: RepoPath, diff: FileDiff, selection: IndexEdit.Selection, order: IndexEdit.LineOrder = .paired)
}

/// ワークスペースのリポジトリの状態を持ち、変化に合わせて読み直すモデル（設計 2.5。仕様 GIT-01、WS-06、WS-07、NFR-03、NFR-11）。
///
/// `WorkspaceSession` が作り、`repository` として持つ。信頼の状態は `Observations` で受ける。
/// 信頼済み（`.trusted`）でない間は、ホストの Git の口を呼ばず、`GitClient` を持たない。
/// git の操作を始める直前にも、その時点の信頼の状態を同期に確かめる（`Observations` の通知を待つ間に取り消されても始めない）。
@MainActor
@Observable
public final class RepositoryModel {
    /// 信頼の状態を読む。`WorkspaceSession.trust` を読む
    public typealias TrustProvider = @MainActor @Sendable () -> WorkspaceTrust

    /// 状態
    public private(set) var state: RepositoryState = .unchecked
    /// 読み込み済みの後の読み直しの最中か
    public private(set) var isRefreshing = false
    /// 最後の読み直しの失敗。状態は前の読み込み済みのまま。次に読み直せたら nil に戻る
    public private(set) var lastRefreshError: (any Error)?

    @ObservationIgnored private let workspaceRoot: URL
    @ObservationIgnored private let opener: any GitRepositoryOpening
    /// 破棄でファイルを読み書きし、ゴミ箱へ移す（T36）
    @ObservationIgnored private let files: any FileContentAccessing & FileManaging
    @ObservationIgnored private var currentTrust: TrustProvider?
    /// 開いたリポジトリ。信頼済みで、開けたときだけ持つ
    @ObservationIgnored private var client: (any GitClient)?
    @ObservationIgnored private var location: RepositoryLocation?
    @ObservationIgnored private var mapping: RepositoryPathMapping?
    @ObservationIgnored private var trustTask: Task<Void, Never>?
    /// 実行中の開く処理か読み直し。いつも高々 1 つ
    @ObservationIgnored private var workTask: Task<Void, Never>?
    /// 始めた処理の世代。結果は、最後に始めた処理のものだけを当てる
    @ObservationIgnored private var generation = 0
    /// 読み直しの Task を作ったが、まだ git を呼んでいない。この間の読み直しの要求は、その Task にまとめる
    @ObservationIgnored private var isReadPending = false
    @ObservationIgnored private var isStopped = false

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.repository")

    /// スナップショットの記録先（ターンの境界。設計 6.4）。信頼済みで、リポジトリを開けたときだけ持つ
    public var snapshotStore: (any SnapshotStore)? {
        client
    }

    /// - Parameters:
    ///   - workspaceRoot: ワークスペースのルート（`WorkspaceSession.rootURL`）。パスの変換に使う
    ///   - opener: リポジトリを開く口（ワークスペースのホスト）
    public init(workspaceRoot: URL, opener: any GitRepositoryOpening, files: any FileContentAccessing & FileManaging) {
        self.workspaceRoot = workspaceRoot
        self.opener = opener
        self.files = files
    }

    isolated deinit {
        trustTask?.cancel()
        workTask?.cancel()
    }

    /// 信頼の状態の購読を始める。最初の値も受ける。2 回目からと、`stop()` の後は何もしない
    public func start(trust: @escaping TrustProvider) {
        guard currentTrust == nil, !isStopped else { return }
        currentTrust = trust
        let observations = Observations { trust() }
        trustTask = Task { [weak self] in
            for await value in observations {
                guard let self, !Task.isCancelled else { return }
                self.trustDidChange(value)
            }
        }
    }

    /// 止める。実行中の処理をキャンセルし、`GitClient` を手放す。以後は何もしない
    public func stop() {
        isStopped = true
        trustTask?.cancel()
        trustTask = nil
        cancelWork()
        releaseClient()
    }

    /// 読み直しを頼む。読み込み済みなら読み直し、使えない・リポジトリでないときは開き直す。それ以外は何もしない
    public func refresh() {
        switch state {
        case .loaded:
            reload()
        case .unavailable, .notRepository:
            open()
        case .unchecked, .restricted, .loading:
            break
        }
    }

    /// 開き直す（git の実行ファイルの設定が変わった。T52、仕様 SET-05）。未確認と制限モードでは何もしない。
    /// それ以外（読み込み済み、読み込み中、リポジトリでない、使えない）は、実行中の処理を止めて `GitClient` を手放し、開き直す
    public func reopen() {
        switch state {
        case .loaded, .loading, .notRepository, .unavailable:
            open()
        case .unchecked, .restricted:
            break
        }
    }

    /// 作業ツリーか `.git` の変化（設計 2.5）。`WorkspaceSession` が渡す
    public func workspaceDidChange(_ change: WorkspaceChange) {
        if client != nil {
            // 読み込み済みか、開いた後の最初の読み込みの最中
            reload()
        } else if case .notRepository = state, change == .repository {
            // `.git` ができたかもしれない
            open()
        }
    }

    // MARK: - 一覧（T41。設計 2.5）

    /// git の一覧（追跡中と、無視されていない未追跡のファイル）のうち、ワークスペースの中のパス（仕様 NAV-01）。
    /// 信頼済みで開けているときだけ。そうでなければ `RepositoryError.notAvailable`
    public func listWorkspaceFiles() async throws -> [WorkspacePath] {
        guard isTrustedNow, let client, let mapping else { throw RepositoryError.notAvailable }
        let paths = try await client.listFiles()
        return try await Self.workspacePaths(of: paths, mapping: mapping)
    }

    /// 内容（blob）を読む（T43。差分のタブ）。信頼済みで開けているときだけ。そうでなければ `RepositoryError.notAvailable`
    public func readBlob(_ source: BlobSource, path: RepoPath, form: BlobForm) async throws -> Data? {
        guard isTrustedNow, let client else { throw RepositoryError.notAvailable }
        return try await client.readBlob(source, path: path, form: form)
    }

    /// 作業ツリーのファイルを、リポジトリのパスで読む（T55。ワークスペースの外の差分のタブ）。
    /// 上限は開く文書と同じ（`OpenDocuments.defaultMaximumFileSize`）。信頼済みで開けているときだけ。
    /// そうでなければ `RepositoryError.notAvailable`
    public func readWorkingTreeFile(_ path: RepoPath) async throws -> Data? {
        guard isTrustedNow, let client else { throw RepositoryError.notAvailable }
        return try await client.readWorkingTreeFile(path, maxSize: OpenDocuments.defaultMaximumFileSize)
    }

    /// リポジトリのパスをワークスペースのパスに変える。外のパスは捨てる。メインアクターの外で動く
    @concurrent
    nonisolated private static func workspacePaths(of paths: [RepoPath], mapping: RepositoryPathMapping) async throws -> [WorkspacePath] {
        var result: [WorkspacePath] = []
        result.reserveCapacity(paths.count)
        for (offset, path) in paths.enumerated() {
            if offset % 4_096 == 0 { try Task.checkCancellation() }
            if let workspacePath = mapping.workspacePath(for: path), !workspacePath.isRoot {
                result.append(workspacePath)
            }
        }
        return result
    }

    // MARK: - 書き込み（T35。設計 2.5、5.3）

    /// ファイル単位のステージ（仕様 GIT-02）
    public func stage(_ paths: [RepoPath]) async throws {
        try await write { try await $0.stage(paths) }
    }

    /// ファイル単位のアンステージ（仕様 GIT-02）
    public func unstage(_ paths: [RepoPath]) async throws {
        try await write { try await $0.unstage(paths) }
    }

    /// 選択単位のステージ・アンステージ（blob 方式。仕様 DF-15）
    public func writeIndexEntry(_ entry: IndexEdit.Result, path: RepoPath, expected: ObjectID?) async throws {
        try await write { try await $0.writeIndexEntry(entry, path: path, expected: expected) }
    }

    /// インデックスの項目が計算したときのままかを照合する（T46）。読むだけなので、後で状態を読み直さない
    public func checkIndexEntry(_ path: RepoPath, expected: ObjectID?) async throws {
        let client = try writableClient()
        try await client.checkIndexEntry(path, expected: expected)
    }

    /// 選択単位の操作を許すか。読むだけなので、後で状態を読み直さない
    public func lineEditingSupport(for path: RepoPath) async throws -> LineEditingSupport {
        let client = try writableClient()
        return try await client.lineEditingSupport(for: path)
    }

    /// 変更を破棄する（設計 2.5 の破棄の入口）。
    ///
    /// 先に `pre-discard` のスナップショットを記録し、記録に失敗したら何も破棄しない。途中で失敗したら、そこで止めて投げる。
    /// 終わったら（失敗しても）状態を読み直す。
    ///
    /// - Returns: 記録したスナップショット。項目が空なら記録せず nil
    /// - Throws: `RepositoryError`（`notAvailable`、`outsideWorkspace`、`workingTreeChanged`）、記録と git とホストの失敗
    @discardableResult
    public func discard(_ items: [DiscardItem]) async throws -> Snapshot? {
        let client = try writableClient()
        guard let mapping else { throw RepositoryError.notAvailable }
        guard !items.isEmpty else { return nil }

        // 1. ホストで扱うパスを、何かする前に変える
        var tracked: [RepoPath] = []
        var untracked: [(path: RepoPath, workspacePath: WorkspacePath, expected: [UInt8]?)] = []
        var lineEdits: [(path: RepoPath, workspacePath: WorkspacePath, current: [UInt8], result: [UInt8])] = []
        for item in items {
            switch item {
            case .trackedFile(let path):
                tracked.append(path)
            case .untrackedFile(let path, let expected):
                guard let workspacePath = mapping.workspacePath(for: path), workspacePath != .root else {
                    throw RepositoryError.outsideWorkspace(path)
                }
                untracked.append((path, workspacePath, expected))
            case .lines(let path, let diff, let selection, let order):
                guard let workspacePath = mapping.workspacePath(for: path), workspacePath != .root else {
                    throw RepositoryError.outsideWorkspace(path)
                }
                lineEdits.append((path, workspacePath, diff.new.bytes, IndexEdit.discard(diff, selection: selection, order: order)))
            }
        }

        defer { reload() }
        // 2. 記録
        let snapshot = try await client.record(.preDiscard, scope: .local)
        // 3. 追跡中のファイル
        try await client.discard(tracked)
        // 4. 未追跡のファイル。照合する内容があれば、ディスクが同じときだけ移す
        for item in untracked {
            if let expected = item.expected {
                try await verifyUnchanged(item.workspacePath, path: item.path, expected: expected)
            }
            try await files.trashItem(at: item.workspacePath)
        }
        // 5. 選択した行。ディスクが差分の新側と同じときだけ書く
        for edit in lineEdits {
            let precondition: WritePrecondition
            do {
                let contents = try await files.readFile(at: edit.workspacePath, maxSize: Int64(edit.current.count))
                guard contents.data.elementsEqual(edit.current) else { throw RepositoryError.workingTreeChanged(edit.path) }
                precondition = .unchanged(contents.stamp)
            } catch WorkspaceError.fileTooLarge, WorkspaceError.modifiedOnDisk {
                throw RepositoryError.workingTreeChanged(edit.path)
            } catch WorkspaceError.itemNotFound where edit.current.isEmpty {
                precondition = .absent
            } catch WorkspaceError.itemNotFound {
                throw RepositoryError.workingTreeChanged(edit.path)
            }
            do {
                _ = try await files.writeFile(Data(edit.result), to: edit.workspacePath, precondition: precondition)
            } catch WorkspaceError.modifiedOnDisk, WorkspaceError.itemExists {
                throw RepositoryError.workingTreeChanged(edit.path)
            }
        }
        return snapshot
    }

    /// ディスクのファイルが、表示した内容と同じかを確かめる。違えば（なくなった、大きすぎるを含む）`workingTreeChanged`
    private func verifyUnchanged(_ workspacePath: WorkspacePath, path: RepoPath, expected: [UInt8]) async throws {
        let contents: FileContents
        do {
            contents = try await files.readFile(at: workspacePath, maxSize: Int64(expected.count))
        } catch WorkspaceError.fileTooLarge, WorkspaceError.modifiedOnDisk, WorkspaceError.itemNotFound {
            throw RepositoryError.workingTreeChanged(path)
        }
        guard contents.data.elementsEqual(expected) else { throw RepositoryError.workingTreeChanged(path) }
    }

    // MARK: - コミットと進行中の操作（T37。仕様 GIT-04、GIT-09、GIT-10）

    /// インデックスの内容をコミットする。マージ中ならマージコミットになる（マージの続行）
    @discardableResult
    public func commit(_ request: CommitRequest) async throws -> ObjectID {
        let client = try writableClient()
        defer { reload() }
        return try await client.commit(request)
    }

    /// HEAD のコミットのメッセージ（amend 用）。読むだけなので、後で状態を読み直さない
    public func headCommitMessage() async throws -> String? {
        try await writableClient().headCommitMessage()
    }

    /// マージのメッセージ（コミットの入力欄に入れる。計画 2 の K12）
    public func mergeMessage() async throws -> String? {
        try await writableClient().mergeMessage()
    }

    /// 進行中の操作を続行・中止・スキップする。読み直しを終えてから返す（失敗しても）。
    ///
    /// 続行やスキップが次のコミットで止まると、進行中の操作と競合が変わる。返った時点で古い状態が残っていると、
    /// 呼び出し側（`RemoteOperations`）が古い競合の数で次の指示を許してしまうため、読み直しを待つ（T49）。
    /// 中止は解決途中の作業ツリーの変更を捨てるので、先に `pre-reset` を記録する。記録に失敗したら中止しない
    /// （仕様 RV-01。計画 3 の M5）
    @discardableResult
    public func control(_ operation: InProgressOperation, _ action: OperationAction) async throws -> OperationOutcome {
        let client = try writableClient()
        if action == .abort {
            _ = try await client.record(.preReset, scope: .local)
        }
        do {
            let outcome = try await client.control(operation, action)
            await reloadAndWait()
            return outcome
        } catch {
            await reloadAndWait()
            throw error
        }
    }

    /// ルートで `git init` を実行し、開き直す。信頼済みでリポジトリでないときだけ行う
    public func initializeRepository() async throws {
        guard isTrustedNow, case .notRepository = state else { throw RepositoryError.notAvailable }
        try await opener.initializeGitRepository(TrustedGitAccess())
        guard isTrustedNow else { return }
        open()
    }

    // MARK: - ブランチ（T38。仕様 GIT-05）

    /// ローカルとリモートのブランチ。読むだけ
    public func branches() async throws -> [Ref] {
        try await writableClient().branches()
    }

    /// ブランチの名前として使えるか。読むだけ
    public func isValidBranchName(_ name: String) async throws -> Bool {
        try await writableClient().isValidBranchName(name)
    }

    /// ブランチを切り替える。終わったら読み直す
    public func switchBranch(_ name: String) async throws {
        try await write { try await $0.switchBranch(name) }
    }

    /// HEAD からブランチを作る。終わったら読み直す
    public func createBranch(_ name: String, switchingTo: Bool) async throws {
        try await write { try await $0.createBranch(name, switchingTo: switchingTo) }
    }

    // MARK: - リモート（T39。仕様 GIT-06、GIT-07、GIT-08）

    /// リモートの名前。読むだけ
    public func remotes() async throws -> [String] {
        try await writableClient().remotes()
    }

    /// すべてのリモートから取ってくる。ストリームが終わったら（失敗やキャンセルでも）読み直す
    public func fetch() throws -> AsyncThrowingStream<RemoteEvent, any Error> {
        relay(try writableClient().fetch())
    }

    /// 上流から取り込む。競合で止まったら `.stopped` が流れる。終わったら読み直す
    public func pull() throws -> AsyncThrowingStream<RemoteEvent, any Error> {
        relay(try writableClient().pull())
    }

    /// ブランチを push する。終わったら読み直す
    public func push(_ request: PushRequest) throws -> AsyncThrowingStream<RemoteEvent, any Error> {
        relay(try writableClient().push(request))
    }

    /// クライアントのストリームを流し直し、終わったら読み直す。消費をやめると、クライアントのストリームの消費もやめる（git が止まる）
    private func relay(_ source: AsyncThrowingStream<RemoteEvent, any Error>) -> AsyncThrowingStream<RemoteEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<RemoteEvent, any Error>.makeStream()
        let task = Task { [weak self] in
            defer { self?.reload() }
            do {
                for try await event in source {
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// 書き込みを `GitClient` に渡し、終わったら（失敗しても）状態を読み直す。
    ///
    /// 書き込みは呼び出し側の Task で動くので、信頼の取り消しや次の変化ではキャンセルしない（設計 2.2）
    private func write(_ operation: @Sendable (any GitClient) async throws -> Void) async throws {
        let client = try writableClient()
        defer { reload() }
        try await operation(client)
    }

    private func writableClient() throws -> any GitClient {
        guard isTrustedNow, let client else { throw RepositoryError.notAvailable }
        return client
    }

    // MARK: - 信頼

    private func trustDidChange(_ trust: WorkspaceTrust) {
        guard !isStopped else { return }
        switch trust {
        case .trusted:
            // 既に開いているか開いている最中なら、そのまま続ける
            switch state {
            case .unchecked, .restricted:
                open()
            case .notRepository, .unavailable, .loading, .loaded:
                break
            }
        case .restricted, .undetermined:
            cancelWork()
            releaseClient()
            isRefreshing = false
            lastRefreshError = nil
            state = trust == .restricted ? .restricted : .unchecked
        }
    }

    /// その時点で信頼済みか。git の操作を始める直前に確かめる
    private var isTrustedNow: Bool {
        !isStopped && currentTrust?() == .trusted
    }

    // MARK: - 開くと読み直し

    /// リポジトリを開き、最初の状態を読む
    private func open() {
        guard isTrustedNow else { return }
        cancelWork()
        releaseClient()
        isRefreshing = false
        lastRefreshError = nil
        state = .loading
        let generation = generation
        let opener = opener
        let workspaceRoot = workspaceRoot
        workTask = Task { [weak self] in
            do {
                let availability = try await opener.openGitRepository(TrustedGitAccess())
                guard let self, self.isCurrent(generation) else { return }
                switch availability {
                case .notRepository:
                    self.state = .notRepository
                case .repository(let client, let location):
                    guard let mapping = RepositoryPathMapping(workspaceRoot: workspaceRoot, workTree: location.workTree) else {
                        Self.logger.error("The workspace root is outside the detected work tree")
                        self.state = .unavailable(RepositoryError.workspaceOutsideWorkTree)
                        return
                    }
                    self.client = client
                    self.location = location
                    self.mapping = mapping
                    let status = try await client.status(includeIgnored: true)
                    guard self.isCurrent(generation) else { return }
                    self.state = .loaded(RepositorySnapshot(location: location, mapping: mapping, status: status))
                }
            } catch {
                guard let self, self.isCurrent(generation), !(error is CancellationError) else { return }
                Self.logger.error("Could not open the repository: \(String(describing: error), privacy: .private)")
                self.releaseClient()
                self.state = .unavailable(error)
            }
        }
    }

    /// 状態を読み直す。実行中の処理はキャンセルし、その結果は捨てる。
    ///
    /// まだ git を呼んでいない読み直しがあれば、それにまとめる（1 回のまとめで `.repository` と `.workTree` の
    /// 2 つの変化が続けて届くため。その読み直しは、これから最新の状態を読む）
    private func reload() {
        guard isTrustedNow, let client, let location, let mapping, !isReadPending else { return }
        cancelWork()
        if case .loaded = state {
            isRefreshing = true
        }
        isReadPending = true
        let generation = generation
        workTask = Task { [weak self] in
            // ここまではメインアクターで、次の await の前に動く
            guard let self, self.isCurrent(generation) else { return }
            self.isReadPending = false
            do {
                let status = try await client.status(includeIgnored: true)
                guard self.isCurrent(generation) else { return }
                self.state = .loaded(RepositorySnapshot(location: location, mapping: mapping, status: status))
                self.isRefreshing = false
                self.lastRefreshError = nil
            } catch {
                guard self.isCurrent(generation), !(error is CancellationError) else { return }
                Self.logger.error("Could not read the repository status: \(String(describing: error), privacy: .private)")
                self.isRefreshing = false
                if case .loaded = self.state {
                    self.lastRefreshError = error
                } else {
                    self.releaseClient()
                    self.state = .unavailable(error)
                }
            }
        }
    }

    /// 読み直しを始め、終わるまで待つ。待つ間に別の読み直しに替わったら、それも待つ（最後の読み直しの結果が当たるまで）
    private func reloadAndWait() async {
        reload()
        var awaited: Task<Void, Never>?
        while let task = workTask, task != awaited {
            awaited = task
            await task.value
        }
    }

    /// 結果を当ててよいか。最後に始めた処理で、まだ信頼済みのとき
    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && isTrustedNow
    }

    /// 実行中の処理をキャンセルし、世代を進める（古い結果を捨てる）
    private func cancelWork() {
        generation += 1
        isReadPending = false
        workTask?.cancel()
        workTask = nil
    }

    private func releaseClient() {
        client = nil
        location = nil
        mapping = nil
    }
}
