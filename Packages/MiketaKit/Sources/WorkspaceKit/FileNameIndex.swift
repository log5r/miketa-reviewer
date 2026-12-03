import Foundation
import Observation
import os

/// git の一覧（ワークスペースの中のパス）を読む口（T41）。セッションが `RepositoryModel.listWorkspaceFiles()` を渡す
public typealias GitFileListing = @MainActor @Sendable () async throws -> [WorkspacePath]

/// ファイル名の索引（設計 2.5。仕様 NAV-01、NFR-01、NFR-04）。クイックオープンの検索の相手。
///
/// `WorkspaceSession` が 1 つ持ち、セッションの開始（監視を始めてルートを読み始めた直後）に `build()` で作り始め、
/// 閉じるときに `stop()` で止める。
/// - 作成: `FileListing.walk` でワークスペース全体を走査する。走査と、名前の正規化（`PreparedIndexBatch`）は
///   メインアクターの外で行い、メインアクターでは塊ごとに表へ入れるだけにする。作成中もできている分で検索できる
/// - 更新: セッションから作業ツリーの変化（`WorkspaceChange.workTree`）を受け、`.item` はその項目を、`.subtree` は
///   その配下を読み直す。作成中に届いた変化は溜めておき、作成の後に反映する。更新は同時に 1 つだけ行う
/// - 検索: `search(_:limit:)` は、表の写し（値型）をメインアクターの外へ渡して `FileNameSearch` で行う
/// - 対象の規則は `FileIndexScope` の 1 か所
/// - 信頼済みの Git リポジトリでは、セッションが `listFromGit(_:)` で git の一覧に切り替える（T41。仕様 NAV-01）。
///   その間は作業ツリーの変化を受けず、リポジトリの状態を読み直すたびに一覧を読み直して、表を丸ごと置き換える
@MainActor
@Observable
public final class FileNameIndex: WorkspaceChangeReceiving {
    /// 索引の状態
    public enum State: Sendable, Hashable {
        /// まだ作り始めていない
        case idle
        /// 作成中。できている分で検索できる
        case building
        /// できた。以後は変化で更新する
        case ready
        /// 止めた（セッションの終了）。検索はできるが、更新しない
        case stopped
    }

    /// 対象の規則
    @ObservationIgnored public let scope: FileIndexScope
    /// 状態
    public private(set) var state: State = .idle
    /// 索引にあるファイルの数
    public private(set) var fileCount = 0
    /// 中身が変わるたびに増える。UI は表示中の検索をやり直すのに使う
    public private(set) var revision: UInt64 = 0

    /// 一覧の出どころ（T41）
    public enum Source: Sendable, Hashable {
        /// ワークスペースの走査（`FileListing.walk`）と、作業ツリーの変化での更新。範囲は `scope`
        case fileSystem
        /// git の一覧（追跡中と、無視されていない未追跡のファイル）
        case git
    }

    /// 一覧の出どころ
    public private(set) var source: Source = .fileSystem

    @ObservationIgnored private let listing: any FileListing
    @ObservationIgnored private var table = FileNameIndexTable()
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    /// まだ反映していない変化（作成中と、更新中に届いたもの）
    @ObservationIgnored private var pendingChanges = WorkspaceChangeSet()
    /// git の一覧を読む口（`source == .git` の間）
    @ObservationIgnored private var gitListing: GitFileListing?
    /// 実行中の git の一覧の読み直し
    @ObservationIgnored private var listTask: Task<Void, Never>?
    /// 読み直しの途中で、もう 1 回読み直すよう頼まれた
    @ObservationIgnored private var needsGitListing = false

    nonisolated private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.index")

    public init(listing: any FileListing, scope: FileIndexScope = .default) {
        self.listing = listing
        self.scope = scope
    }

    isolated deinit {
        buildTask?.cancel()
        updateTask?.cancel()
        listTask?.cancel()
    }

    /// 表の写し。検索に渡す
    public var snapshot: FileNameIndexSnapshot {
        table.snapshot
    }

    /// 作り始める。`idle` のときだけ働く
    public func build() {
        guard state == .idle else { return }
        state = .building
        // ルートは常にディレクトリとして持つ（ルート自身の変化で全体を読み直さない）
        table.insert(PreparedIndexBatch(directories: [PreparedIndexBatch.Directory(path: .root, units: [])]))
        let listing = listing
        let scope = scope
        buildTask = Task { [weak self] in
            do {
                let chunks = listing.walk(from: .root, skippingDirectoriesNamed: scope.excludedDirectoryNames)
                for try await chunk in chunks {
                    let batch = try await Self.prepare(chunk, scope: scope)
                    guard let self, !Task.isCancelled else { return }
                    self.insert(batch)
                }
            } catch is CancellationError {
                return
            } catch {
                // 始点（ルート）が読めないときだけ失敗する（配下の読めないディレクトリは walk が飛ばす）
                Self.logger.error("索引を作れなかった: \(String(describing: error))")
            }
            guard !Task.isCancelled else { return }
            self?.finishBuild()
        }
    }

    /// 作成と更新を止める（セッションの終了）。以後は変化を受けない
    public func stop() {
        state = .stopped
        buildTask?.cancel()
        buildTask = nil
        updateTask?.cancel()
        updateTask = nil
        listTask?.cancel()
        listTask = nil
        pendingChanges = WorkspaceChangeSet()
        gitListing = nil
    }

    /// 作成と更新が落ち着くまで待つ（テスト用）
    public func waitUntilSettled() async {
        while let task = buildTask ?? updateTask ?? listTask {
            await task.value
            if buildTask == task { buildTask = nil }
            if updateTask == task { updateTask = nil }
            if listTask == task { listTask = nil }
        }
    }

    // MARK: - git の一覧（T41。設計 2.5）

    /// git の一覧に切り替え、一覧を読み直す。セッションがリポジトリを読み込むたびに呼ぶ。
    ///
    /// 走査からの切り替えでは、走査の作成と更新をキャンセルし、一覧ができるまで前の中身で検索できる。
    /// 読み直しは同時に 1 つで、途中で頼まれたら終わった後に 1 回だけ読み直す。止めた後は何もしない
    public func listFromGit(_ list: @escaping GitFileListing) {
        guard state != .stopped else { return }
        gitListing = list
        if source != .git {
            source = .git
            buildTask?.cancel()
            buildTask = nil
            updateTask?.cancel()
            updateTask = nil
            pendingChanges = WorkspaceChangeSet()
            if state == .idle || state == .ready {
                state = .building
            }
        }
        needsGitListing = true
        startGitListingIfNeeded()
    }

    /// 走査に戻す（制限モード、リポジトリでない、使えない）。表を空にして作り直す。走査のときと、止めた後は何もしない
    public func listFromFileSystem() {
        guard state != .stopped, source == .git else { return }
        source = .fileSystem
        gitListing = nil
        needsGitListing = false
        listTask?.cancel()
        listTask = nil
        table = FileNameIndexTable()
        didChangeContents()
        state = .idle
        build()
    }

    private func startGitListingIfNeeded() {
        guard source == .git, needsGitListing, listTask == nil, let gitListing else { return }
        needsGitListing = false
        listTask = Task { [weak self] in
            let table: FileNameIndexTable?
            do {
                let paths = try await gitListing()
                table = try await Self.makeTable(paths)
            } catch is CancellationError {
                return
            } catch {
                // 前の中身のまま。信頼の取り消しなどでは、セッションが走査に戻す
                Self.logger.error("git の一覧を読めなかった: \(String(describing: error))")
                table = nil
            }
            guard let self, !Task.isCancelled else { return }
            self.listTask = nil
            if let table {
                self.table = table
                self.didChangeContents()
            }
            if self.state == .building {
                self.state = .ready
            }
            self.startGitListingIfNeeded()
        }
    }

    /// git の一覧から表を作る。メインアクターの外で動く
    @concurrent
    nonisolated static func makeTable(_ paths: [WorkspacePath]) async throws -> FileNameIndexTable {
        var table = FileNameIndexTable()
        table.insert(PreparedIndexBatch(directories: [PreparedIndexBatch.Directory(path: .root, units: [])]))
        table.insert(try PreparedIndexBatch.make(files: paths))
        return table
    }

    /// `text` に一致するファイルを、順位の高い順に `limit` 件まで返す（設計 2.5）。
    /// メインアクターの外で探す。呼び出し側の Task がキャンセルされたら `CancellationError` を投げる
    public func search(_ text: String, limit: Int = FileNameSearch.defaultLimit) async throws -> [FileNameMatch] {
        try await FileNameSearch.search(text, in: table.snapshot, limit: limit)
    }

    // MARK: - 変化（設計 3.4）

    public func workspaceDidChange(_ change: WorkspaceChange) {
        guard source == .fileSystem, case .workTree(let changes) = change, state == .building || state == .ready else { return }
        pendingChanges.formUnion(changes)
        startUpdateIfNeeded()
    }

    // MARK: - 実装

    private func insert(_ batch: PreparedIndexBatch) {
        guard !batch.isEmpty else { return }
        table.insert(batch)
        didChangeContents()
    }

    private func finishBuild() {
        guard state == .building else { return }
        buildTask = nil
        state = .ready
        startUpdateIfNeeded()
    }

    private func didChangeContents() {
        fileCount = table.fileCount
        revision &+= 1
    }

    /// 溜まった変化を読み直す。作成中、更新中は、終わってから行う
    private func startUpdateIfNeeded() {
        guard state == .ready, updateTask == nil, !pendingChanges.isEmpty else { return }
        let changes = pendingChanges
        pendingChanges = WorkspaceChangeSet()
        let request = UpdateRequest(
            subtrees: Array(changes.subtrees),
            items: changes.items.map { ($0, table.containsDirectory($0)) }
        )
        let listing = listing
        let scope = scope
        updateTask = Task { [weak self] in
            let update: IndexUpdate
            do {
                update = try await Self.collect(request, listing: listing, scope: scope)
            } catch {
                return   // キャンセルだけが届く
            }
            guard let self, !Task.isCancelled else { return }
            self.updateTask = nil
            self.apply(update)
            self.startUpdateIfNeeded()
        }
    }

    private func apply(_ update: IndexUpdate) {
        guard !update.removals.isEmpty || !update.additions.isEmpty else { return }
        for path in update.removals {
            table.remove(path)
        }
        table.insert(update.additions)
        didChangeContents()
    }

    /// 読み直す変化。`items` は、パスと、そのパスがいま索引にディレクトリとしてあるか
    struct UpdateRequest: Sendable {
        var subtrees: [WorkspacePath]
        var items: [(path: WorkspacePath, isIndexedDirectory: Bool)]
    }

    /// 読み直した結果。`removals` を除いてから `additions` を入れる
    struct IndexUpdate: Sendable {
        /// そのパスのファイルと、ディレクトリならその配下を除く
        var removals: [WorkspacePath] = []
        var additions = PreparedIndexBatch()
    }

    /// 一覧の塊から、索引に入れる項目を作る。メインアクターの外で動く
    @concurrent
    nonisolated static func prepare(_ entries: [FileEntry], scope: FileIndexScope) async throws -> PreparedIndexBatch {
        try PreparedIndexBatch.make(from: entries, scope: scope)
    }

    /// 変化のあったパスを読み直す。メインアクターの外で動く。キャンセルだけを投げる
    @concurrent
    nonisolated static func collect(_ request: UpdateRequest, listing: any FileListing, scope: FileIndexScope) async throws -> IndexUpdate {
        var update = IndexUpdate()
        var entries: [FileEntry] = []

        /// 項目を確かめる。読めなければ（消えた、権限がない）nil
        func entry(at path: WorkspacePath) async throws -> FileEntry? {
            do {
                return try await listing.entry(at: path)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }

        /// ディレクトリとその配下を読む。途中で読めなくなったら、読めた分だけ
        func walk(_ directory: FileEntry) async throws {
            entries.append(directory)
            do {
                for try await chunk in listing.walk(from: directory.path, skippingDirectoriesNamed: scope.excludedDirectoryNames) {
                    entries += chunk
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.logger.info("索引の更新で読めないディレクトリを飛ばした: \(directory.path.description), \(String(describing: error))")
            }
        }

        for path in request.subtrees where !scope.isInsideExcludedDirectory(path) {
            update.removals.append(path)
            guard let found = try await entry(at: path) else { continue }
            if found.kind == .directory {
                if path.isRoot || scope.descendsInto(directoryNamed: path.name) {
                    try await walk(found)
                }
            } else {
                entries.append(found)
            }
        }
        for (path, isIndexedDirectory) in request.items where !scope.isInsideExcludedDirectory(path) {
            guard let found = try await entry(at: path) else {
                update.removals.append(path)
                continue
            }
            switch found.kind {
            case .directory:
                // 索引にあるディレクトリ自身の変化（属性など）では読み直さない。新しいディレクトリは配下を読む
                if !isIndexedDirectory, path.isRoot || scope.descendsInto(directoryNamed: path.name) {
                    try await walk(found)
                }
            default:
                if isIndexedDirectory {
                    update.removals.append(path)
                }
                if scope.includesKind(found.kind) {
                    entries.append(found)
                } else {
                    update.removals.append(path)
                }
            }
        }
        update.additions = try PreparedIndexBatch.make(from: entries, scope: scope)
        return update
    }
}
