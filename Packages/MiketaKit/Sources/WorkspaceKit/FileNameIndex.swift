import Foundation
import Observation
import os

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

    @ObservationIgnored private let listing: any FileListing
    @ObservationIgnored private var table = FileNameIndexTable()
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    /// まだ反映していない変化（作成中と、更新中に届いたもの）
    @ObservationIgnored private var pendingChanges = WorkspaceChangeSet()

    nonisolated private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.index")

    public init(listing: any FileListing, scope: FileIndexScope = .default) {
        self.listing = listing
        self.scope = scope
    }

    isolated deinit {
        buildTask?.cancel()
        updateTask?.cancel()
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
        pendingChanges = WorkspaceChangeSet()
    }

    /// 作成と更新が落ち着くまで待つ（テスト用）
    public func waitUntilSettled() async {
        while let task = buildTask ?? updateTask {
            await task.value
            if buildTask == task { buildTask = nil }
            if updateTask == task { updateTask = nil }
        }
    }

    /// `text` に一致するファイルを、順位の高い順に `limit` 件まで返す（設計 2.5）。
    /// メインアクターの外で探す。呼び出し側の Task がキャンセルされたら `CancellationError` を投げる
    public func search(_ text: String, limit: Int = FileNameSearch.defaultLimit) async throws -> [FileNameMatch] {
        try await FileNameSearch.search(text, in: table.snapshot, limit: limit)
    }

    // MARK: - 変化（設計 3.4）

    public func workspaceDidChange(_ change: WorkspaceChange) {
        guard case .workTree(let changes) = change, state == .building || state == .ready else { return }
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
