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

    /// - Parameters:
    ///   - workspaceRoot: ワークスペースのルート（`WorkspaceSession.rootURL`）。パスの変換に使う
    ///   - opener: リポジトリを開く口（ワークスペースのホスト）
    public init(workspaceRoot: URL, opener: any GitRepositoryOpening) {
        self.workspaceRoot = workspaceRoot
        self.opener = opener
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

    /// 選択単位の操作を許すか。読むだけなので、後で状態を読み直さない
    public func lineEditingSupport(for path: RepoPath) async throws -> LineEditingSupport {
        let client = try writableClient()
        return try await client.lineEditingSupport(for: path)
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
