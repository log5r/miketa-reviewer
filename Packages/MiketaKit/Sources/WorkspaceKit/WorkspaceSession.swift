import Foundation
import GitKit
import Observation
import os

/// 1 つのワークスペース（開いたフォルダ）の状態を束ねるモデル（設計 2.2、2.5）。
///
/// ウィンドウごとに 1 つ作り、ウィンドウ内の部品は初期化時にこれを受け取る。ホスト、監視の購読、ファイルツリー、
/// 開いている文書の一覧（T11）、ファイル名の索引（T20）を持つ。外部変更の反映（T13）は、同じ変化の流れを受け取る部品として後から足す。
///
/// 信頼の状態（`trust`。仕様 WS-07、設計 2.5）も持つ。git の実行（フェーズ 2）とエージェントのセッションの開始
/// （フェーズ 3）は、`isTrusted` が真のときだけ行う。リポジトリの状態（`repository`。T34）は、信頼の状態を購読して
/// 信頼済みの間だけ git を実行する。
@MainActor
@Observable
public final class WorkspaceSession {
    /// ワークスペースのルートのフォルダ。ウィンドウのタイトルとプロキシアイコンに使う。
    ///
    /// 呼び出し側がシンボリックリンクを解決した絶対パスのファイル URL を渡す。本型は検証も正規化もしない。
    public let rootURL: URL
    /// ワークスペースのホスト
    public let host: any WorkspaceHost
    /// ファイルツリーのモデル
    public let fileTree: FileTree
    /// 開いている文書の一覧（T11）。ファイルを開く要求の既定の受け手で、ファイルツリーの次に変化を受け取る（T13）
    public let documents: OpenDocuments
    /// ファイル名の索引（T20、クイックオープン）。`start()` で作り始め、`close()` で止める
    public let fileIndex: FileNameIndex
    /// リポジトリの状態（T34）。監視を始めた後に動かし始め、`close()` で止める
    public let repository: RepositoryModel
    /// fetch・pull・push とブランチの切り替え・作成（T48）。`repository` と一緒に動かし始め、`close()` で止める
    public let remote: RemoteOperations
    /// レビューコメントの下書き（T71。RV-02）。メモリの上だけに持つ
    public let reviewComments = ReviewComments()
    /// 監視の状態
    public private(set) var watchStatus: WatchStatus = .idle
    /// 信頼の状態（仕様 WS-07）。`.trusted` 以外は制限モードとして扱う
    public private(set) var trust: WorkspaceTrust = .undetermined

    /// 信頼済みか。git の実行（状態の取得を含む）とエージェントのセッションの開始は、これが真のときだけ行う
    public var isTrusted: Bool {
        trust == .trusted
    }
    /// ファイルを開く要求の受け手（設計 2.5）。1 つだけで、弱く持つ。初期化時に `documents` を設定する
    @ObservationIgnored public weak var fileOpenHandler: (any FileOpenRequestHandling)?

    @ObservationIgnored private let startFeed: @Sendable () async throws -> AsyncStream<WorkspaceChange>
    @ObservationIgnored private var changeReceivers: [any WorkspaceChangeReceiving] = []
    @ObservationIgnored private var lifecycleTask: Task<Void, Never>?
    /// リポジトリの状態から索引の一覧の出どころを決める購読（T41）
    @ObservationIgnored private var repositoryTask: Task<Void, Never>?
    /// 信頼の記録の読み書き先。nil なら記録を読まず、判定はメモリ上だけで変える
    @ObservationIgnored private let trustBinding: WorkspaceTrustBinding?
    /// `decideTrust(_:)` を呼んだか。呼んだ後に読み終えた記録で状態を上書きしない
    @ObservationIgnored private var hasDecidedTrust = false
    /// 差分のタブの計算（T43）。タブごとに高々 1 つ
    @ObservationIgnored private var diffTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.session")

    /// - Parameters:
    ///   - clock: 変化をまとめる時計。テストでは手で進める時計を渡す
    ///   - coalescing: 変化をまとめる間隔（NFR-03）
    ///   - trust: 信頼の記録の読み書き先（設計 7.3）。nil なら記録を読み書きしない
    ///   - makeTextDocument: 開いた文書のバッファを作る（アプリの textStorage。設計 2.5、8.1）
    public init<C: Clock<Duration>>(
        rootURL: URL,
        host: any WorkspaceHost,
        clock: C,
        coalescing: CoalescingPolicy = .default,
        trust: WorkspaceTrustBinding? = nil,
        makeTextDocument: @escaping TextDocumentFactory
    ) {
        self.rootURL = rootURL
        self.host = host
        trustBinding = trust
        let feed = FileChangeFeed(watcher: host, clock: clock, policy: coalescing)
        startFeed = { try await feed.start() }
        fileTree = FileTree(listing: host)
        documents = OpenDocuments(content: host, makeTextDocument: makeTextDocument)
        fileIndex = FileNameIndex(listing: host)
        repository = RepositoryModel(workspaceRoot: rootURL, opener: host, files: host)
        remote = RemoteOperations(repository: repository)
        fileOpenHandler = documents
        documents.diffLoader = self
        documents.turnChangeReader = self
        // 開いている文書は、ファイルツリーの次に変化を受け取る（外部変更の反映。T13、設計 2.5）
        changeReceivers = [documents]
    }

    public convenience init(
        rootURL: URL,
        host: any WorkspaceHost,
        trust: WorkspaceTrustBinding? = nil,
        makeTextDocument: @escaping TextDocumentFactory
    ) {
        self.init(rootURL: rootURL, host: host, clock: ContinuousClock(), trust: trust, makeTextDocument: makeTextDocument)
    }

    isolated deinit {
        lifecycleTask?.cancel()
        repositoryTask?.cancel()
        fileTree.cancelLoading()
        documents.cancelLoading()
        fileIndex.stop()
        repository.stop()
        remote.stop()
    }

    /// 監視を始めてからルートを読む（設計 3.5）。2 回目からは何もしない
    public func start() {
        guard watchStatus == .idle else { return }
        watchStatus = .starting
        let startFeed = startFeed
        // セッションを強く持たない。閉じずに解放されたときは isolated deinit が Task を止める
        lifecycleTask = Task { [weak self] in
            let changes: AsyncStream<WorkspaceChange>?
            do {
                changes = try await startFeed()
            } catch {
                if !(error is CancellationError) {
                    Self.logger.error("監視を始められなかった: \(String(describing: error))")
                }
                changes = nil
            }
            // 閉じられていれば、受け取った流れは捨てる（捨てると監視が止まる）
            guard !Task.isCancelled, let changes = self?.didStartWatching(changes) else { return }
            for await change in changes {
                guard let session = self else { return }
                session.dispatch(change)
            }
            if !Task.isCancelled {
                self?.watchDidEnd()
            }
        }
    }

    /// 監視と読み込みを止める。ウィンドウを閉じるときに呼ぶ
    public func close() {
        guard watchStatus != .closed else { return }
        watchStatus = .closed
        lifecycleTask?.cancel()
        repositoryTask?.cancel()
        repositoryTask = nil
        fileTree.cancelLoading()
        documents.cancelLoading()
        fileIndex.stop()
        repository.stop()
        remote.stop()
    }

    /// `close()` の後、監視の Task が終わるまで待つ（テスト用）
    public func waitUntilClosed() async {
        await lifecycleTask?.value
    }

    /// ファイルを開く要求を受け手に渡す（設計 2.5）。受け手がいなければ捨てる。
    /// ツリー、クイックオープン、検索は、受け手の有無を見ずにここへ出す
    public func requestOpen(_ request: FileOpenRequest) {
        fileOpenHandler?.handleOpenRequest(request)
    }

    /// 変化を受け取る部品を足す。ファイルツリーと開いている文書（`documents`）の後に、足した順に渡す。
    /// その後にリポジトリの状態（`repository`）、最後に索引（`fileIndex`）にセッションが渡す（設計 2.5、3.5）
    public func addChangeReceiver(_ receiver: any WorkspaceChangeReceiving) {
        changeReceivers.append(receiver)
    }

    // MARK: - 信頼（仕様 WS-07、設計 2.5）

    /// 信頼の記録を読んで `trust` を決める。記録がないか読めなければ `.undetermined` のまま（信頼済みにしない）。
    ///
    /// 記録の読み書き先がなければ何もしない。`decideTrust(_:)` の後に読み終えた結果は捨てる。
    public func loadTrust() async {
        guard let trustBinding, !hasDecidedTrust else { return }
        let decision = await trustBinding.store.decision(for: trustBinding.workspaceID)
        guard !hasDecidedTrust else { return }
        trust = WorkspaceTrust(decision)
    }

    /// 判定を決める。先に `trust` を変えてから、読み書き先があれば記録する。
    ///
    /// - Throws: `WorkspaceError.stateFileFailed`（記録できなかった）。そのときも `trust` は戻さない
    ///   （このセッションでは選んだとおりにし、次に開くときにまた確認する）
    public func decideTrust(_ decision: TrustDecision) async throws {
        hasDecidedTrust = true
        trust = WorkspaceTrust(decision)
        guard let trustBinding else { return }
        try await trustBinding.store.record(decision, for: trustBinding.workspaceID)
    }

    /// 信頼を取り消す（設計 2.2）。先に `trust` を `.restricted` にしてから、読み書き先があれば記録を消す。
    ///
    /// リポジトリの状態の読み取りはキャンセルされ、`GitClient` は手放される（`repository` が信頼の変化を受ける）。
    /// 記録を消すので、次に開くときにまた確認する。
    /// - Throws: `WorkspaceError.stateFileFailed`（記録を消せなかった）。そのときも `trust` は戻さない
    public func revokeTrust() async throws {
        hasDecidedTrust = true
        trust = .restricted
        guard let trustBinding else { return }
        try await trustBinding.store.removeDecision(for: trustBinding.workspaceID)
    }

    // MARK: - 監視

    /// 監視を始めた（`changes` が nil なら始められなかった）。ルートを読み始め、索引を作り始めて、受け取る流れを返す。
    ///
    /// 索引は、監視を始めた後（作成中の変化を取りこぼさない）、ルートの一覧を頼んだ後に作り始める（設計 2.5）。
    /// リポジトリの状態も、監視を始めた後に動かし始める。監視を始められなかったときも、信頼済みなら 1 回は読む
    private func didStartWatching(_ changes: AsyncStream<WorkspaceChange>?) -> AsyncStream<WorkspaceChange>? {
        watchStatus = changes == nil ? .unavailable : .watching
        fileTree.loadRoot()
        fileIndex.build()
        repository.start { [weak self] in self?.trust ?? .undetermined }
        remote.start()
        observeRepository()
        return changes
    }

    /// 索引の一覧を、信頼済みの Git リポジトリでは git の一覧に、それ以外では走査にする（T41。設計 2.5。仕様 NAV-01）。
    /// 読み込み済みになるたび（読み直しのたび）に git の一覧を読み直す。読み込み中は何もしない
    private func observeRepository() {
        let repository = repository
        let observations = Observations { repository.state }
        repositoryTask = Task { [weak self] in
            for await state in observations {
                guard let self, !Task.isCancelled else { return }
                self.repositoryStateDidChange(state)
            }
        }
    }

    private func repositoryStateDidChange(_ state: RepositoryState) {
        // 差分のタブは、作業ツリーかインデックスが変わって状態を読み直すたびに計算し直す（T43）
        if case .loading = state {} else {
            documents.invalidateDiffs()
        }
        switch state {
        case .loaded:
            fileIndex.listFromGit { [weak repository] in
                guard let repository else { throw CancellationError() }
                return try await repository.listWorkspaceFiles()
            }
        case .unchecked, .restricted, .notRepository, .unavailable:
            fileIndex.listFromFileSystem()
        case .loading:
            break
        }
    }

    private func watchDidEnd() {
        guard watchStatus == .watching else { return }
        Self.logger.error("監視が途中で終わった")
        watchStatus = .unavailable
    }

    private func dispatch(_ change: WorkspaceChange) {
        fileTree.workspaceDidChange(change)
        for receiver in changeReceivers {
            receiver.workspaceDidChange(change)
        }
        repository.workspaceDidChange(change)
        fileIndex.workspaceDidChange(change)
    }
}

/// 監視の状態（設計 2.5）
public enum WatchStatus: Sendable, Hashable {
    /// まだ始めていない
    case idle
    /// 監視を始めている
    case starting
    /// 変化を受け取っている
    case watching
    /// 監視を始められなかったか、途中で終わった。ツリーは読めるが、自動では更新されない
    case unavailable
    /// 閉じた
    case closed
}

/// 作業ツリーと `.git` の変化を受け取る部品（設計 2.5）。`WorkspaceSession` がメインアクターで同期に渡す
@MainActor
public protocol WorkspaceChangeReceiving: AnyObject {
    func workspaceDidChange(_ change: WorkspaceChange)
}

// MARK: - 差分のタブ（T43。設計 2.5 の「差分のタブ」）

extension WorkspaceSession: DiffLoading {
    /// 差分のタブの両側を読み、差分を計算する。前の計算は止め、古い結果は捨てる。
    /// 計算し直しの間は前の内容を見せたままにする
    public func loadDiff(of document: OpenDocument) {
        guard let diff = document.diff, let comparison = diff.comparison else { return }
        let key = ObjectIdentifier(document)
        diffTasks.removeValue(forKey: key)?.cancel()
        let generation = diff.beginLoading()
        guard case .loaded(let snapshot) = repository.state else {
            diff.deliver(.failed(RepositoryError.notAvailable), generation: generation)
            return
        }
        // ワークスペースの外の差分のタブ（T55）はリポジトリのパスを持つ。作業ツリーはリポジトリの口で読む
        let workingTree: WorkingTreeSource
        let repoPath: RepoPath
        if let outside = document.outsideWorkspacePath {
            repoPath = outside
            workingTree = .repository(outside)
        } else {
            repoPath = snapshot.mapping.repoPath(for: document.path)
            workingTree = .workspace(document.path)
        }
        let entry = snapshot.status.entries.first { $0.path == repoPath }
        let allowsLargeFile = diff.allowsLargeFile
        let repository = repository
        let host = host
        diffTasks[key] = Task { [weak self, weak document] in
            let result: Result<DiffTabContent, any Error>
            do {
                let input = try await Self.readDiffInput(
                    workingTree: workingTree, repoPath: repoPath, entry: entry, comparison: comparison,
                    allowsLargeFile: allowsLargeFile, repository: repository, files: host
                )
                var content = try await DiffTabComputer.compute(input)
                if case .repository = workingTree {
                    content.editBasis?.isOutsideWorkspace = true
                }
                result = .success(content)
            } catch is CancellationError {
                return
            } catch {
                result = .failure(error)
            }
            guard let self, let document, let diff = document.diff, diff.generation == generation,
                !document.isClosed, !Task.isCancelled
            else { return }
            self.diffTasks[key] = nil
            switch result {
            case .success(let content):
                diff.deliver(.loaded(content), generation: generation)
            case .failure(let error):
                Self.logger.error("差分を計算できなかった: \(String(describing: error), privacy: .private)")
                diff.deliver(.failed(error), generation: generation)
            }
        }
    }

    public func cancelDiff(of document: OpenDocument) {
        diffTasks.removeValue(forKey: ObjectIdentifier(document))?.cancel()
        document.diff?.cancelLoading()
    }

    /// 差分の計算が落ち着くまで待つ（テスト用）
    public func waitForPendingDiffs() async {
        while let (key, task) = diffTasks.first {
            await task.value
            if diffTasks[key] == task {
                diffTasks[key] = nil
            }
        }
    }

    /// 作業ツリーの読み先（T55）
    private enum WorkingTreeSource: Sendable {
        /// ワークスペースの中。ホストで読む
        case workspace(WorkspacePath)
        /// ワークスペースの外。リポジトリの口（`RepositoryModel.readWorkingTreeFile(_:)`）で読む
        case repository(RepoPath)
    }

    /// 両側の内容を読む。名前変更（`TrackedChange.originalPath`）は旧側を元のパスで読む。
    ///
    /// 作業ツリーと比べるとき、旧側はまず生の blob を読み、Git LFS のポインタかシンボリックリンクでなければ作業ツリーの形で
    /// 読み直す（`--filters` は smudge のフィルタを通し、LFS の実体を取りに行きうるため）。旧側が LFS のポインタなら、
    /// 新側（作業ツリーの実体）もポインタの形にして比べる（DF-17。実体は比べない）
    private static func readDiffInput(
        workingTree: WorkingTreeSource,
        repoPath: RepoPath,
        entry: StatusEntry?,
        comparison: DiffComparison,
        allowsLargeFile: Bool,
        repository: RepositoryModel,
        files: any FileContentAccessing
    ) async throws -> DiffTabComputer.Input {
        var oldPath = repoPath
        if case .tracked(let change) = entry, let original = DiffTabComputer.renamedFrom(change, comparison: comparison) {
            oldPath = original
        }
        let stored = try await repository.readBlob(comparison.oldSource, path: oldPath, form: .stored)
        let oldIsLFSPointer = stored.flatMap { GitParser.lfsPointer($0) } != nil
        var oldIsSymbolicLink = false
        if case .tracked(let change) = entry {
            oldIsSymbolicLink = DiffTabComputer.modes(of: change, comparison: comparison).0 == .symbolicLink
        }
        let old: Data? = if comparison.blobForm == .workingTree, stored != nil, !oldIsLFSPointer, !oldIsSymbolicLink {
            try await repository.readBlob(comparison.oldSource, path: oldPath, form: .workingTree)
        } else {
            stored
        }
        let new: Data? = if comparison.includesWorkingTree {
            switch workingTree {
            case .workspace(let path):
                try await readWorkingTree(path, from: files, asLFSPointer: oldIsLFSPointer)
            case .repository(let path):
                try await lfsPointerIfNeeded(try await repository.readWorkingTreeFile(path), asLFSPointer: oldIsLFSPointer)
            }
        } else {
            try await repository.readBlob(.index, path: repoPath, form: .stored)
        }
        try Task.checkCancellation()
        return DiffTabComputer.Input(old: old, new: new, entry: entry, comparison: comparison, allowsLargeFile: allowsLargeFile)
    }

    /// 作業ツリーのファイル。シンボリックリンクは、git の blob と同じくリンク先のパスの文字列にする（たどらない）。
    /// `asLFSPointer` なら、ポインタでない内容（smudge した実体）を LFS のポインタの形にする。
    /// ない、通常のファイルでない（ディレクトリ、サブモジュール）なら nil
    @concurrent
    private nonisolated static func readWorkingTree(
        _ path: WorkspacePath,
        from files: any FileContentAccessing,
        asLFSPointer: Bool
    ) async throws -> Data? {
        do {
            if let link = try await files.readSymbolicLink(at: path) {
                return link
            }
            let data = try await files.readFile(at: path, maxSize: OpenDocuments.defaultMaximumFileSize).data
            return try await lfsPointerIfNeeded(data, asLFSPointer: asLFSPointer)
        } catch WorkspaceError.itemNotFound, WorkspaceError.notARegularFile {
            return nil
        }
    }

    /// `asLFSPointer` なら、ポインタでない内容（smudge した実体）を LFS のポインタの形にする
    @concurrent
    private nonisolated static func lfsPointerIfNeeded(_ data: Data?, asLFSPointer: Bool) async throws -> Data? {
        guard asLFSPointer, let data, GitParser.lfsPointer(data) == nil else { return data }
        try Task.checkCancellation()
        return DiffTabComputer.lfsPointer(of: data)
    }
}

// MARK: - ターンの差分のタブ（T70。設計 2.5 の「ターンの差分のタブ」）

extension WorkspaceSession: TurnChangeReading {
    public func turnChangeLocation(for target: TurnChangeTarget) -> DiffTabLocation? {
        guard case .loaded(let snapshot) = repository.state else { return nil }
        if let path = snapshot.mapping.workspacePath(for: target.path), !path.isRoot {
            return .workspace(path)
        }
        return target.path.isValidUTF8 ? .outsideWorkspace(target.path) : nil
    }

    /// 両側の内容をスナップショットのコミットから読む。追加は旧側なし、削除は新側なし。モードとオブジェクト（サブモジュールの
    /// コミット）は 2 つのスナップショットのツリーの差分から取る（内容だけでは、モードだけの変化とサブモジュールの変化が分からない）
    public func readTurnChange(_ target: TurnChangeTarget) async throws -> TurnChangeComputer.Input {
        let repository = repository
        let change = try await treeChange(for: target)
        let old: Data? = if let oldPath = target.oldPath, change?.oldMode != .submodule {
            try await repository.readBlob(.revision(target.start.commit), path: oldPath, form: .workingTree)
        } else {
            nil
        }
        let new: Data? = target.hasNewSide && change?.newMode != .submodule
            ? try await repository.readBlob(.revision(target.end.commit), path: target.path, form: .workingTree)
            : nil
        let renamedFrom: RepoPath? = target.file.kind == .renamed ? target.oldPath : nil
        return TurnChangeComputer.Input(
            old: old, new: new, renamedFrom: renamedFrom, similarity: renamedFrom == nil ? nil : change?.similarity,
            oldMode: change?.oldMode ?? .none, newMode: change?.newMode ?? .none,
            oldID: change?.oldID, newID: change?.newID
        )
    }

    /// 採否（T73）の前提。今の作業ツリー対インデックスの両側を Git の差分のタブと同じく読み、ターンの差分の両側と比べる
    public func reviewBasis(for target: TurnChangeTarget, turn: TurnChangeComputer.Input) async throws -> DiffEditBasis? {
        guard case .loaded(let snapshot) = repository.state, let location = turnChangeLocation(for: target) else { return nil }
        let repoPath = target.path
        let workingTree: WorkingTreeSource = switch location {
        case .workspace(let path): .workspace(path)
        case .outsideWorkspace(let path): .repository(path)
        }
        let entry = snapshot.status.entries.first { $0.path == repoPath }
        let input = try await Self.readDiffInput(
            workingTree: workingTree, repoPath: repoPath, entry: entry, comparison: .workingTreeToIndex,
            allowsLargeFile: turn.allowsLargeFile, repository: repository, files: host
        )
        var basis = TurnChangeReview.basis(turn: turn, workingTree: input)
        if case .repository = workingTree {
            basis?.isOutsideWorkspace = true
        }
        return basis
    }

    /// タブのファイルの、2 つのスナップショットのツリーの差分の項目。記録先を開けていない、見つからないなら nil
    private func treeChange(for target: TurnChangeTarget) async throws -> TreeChange? {
        guard let store = repository.snapshotStore, let start = Self.snapshot(target.start, kind: .turnStart),
              let end = Self.snapshot(target.end, kind: .turnEnd)
        else { return nil }
        let path = target.path
        return try await store.changes(from: start, to: end).first { change in
            target.hasNewSide ? change.newPath == path : change.oldPath == path
        }
    }

    /// 2 つのスナップショットの間で変わったファイル（`SnapshotStore.changes`）
    public func turnChanges(
        from start: TurnSummaryRecord.SnapshotReference,
        to end: TurnSummaryRecord.SnapshotReference
    ) async throws -> [TurnSummaryRecord.ChangedFile] {
        guard let store = repository.snapshotStore, let startSnapshot = Self.snapshot(start, kind: .turnStart),
              let endSnapshot = Self.snapshot(end, kind: .turnEnd)
        else { throw RepositoryError.notAvailable }
        return try await store.changes(from: startSnapshot, to: endSnapshot).map(TurnSummaryRecord.ChangedFile.init)
    }

    /// 今もある参照。記録先を開けていなければ nil
    public func existingSnapshots(_ refNames: Set<String>) async -> Set<String>? {
        guard let store = repository.snapshotStore else { return nil }
        let scopes = Set(refNames.compactMap(Self.scope(ofRefName:)))
        var existing = Set<String>()
        for scope in scopes {
            guard let snapshots = try? await store.list(scope: scope) else { return nil }
            existing.formUnion(snapshots.map(\.refName).filter(refNames.contains))
        }
        return existing
    }

    /// 参照の名前（`refs/miketa/<作業ツリー>/<範囲>/<番号>-<種類>`）の範囲
    static func scope(ofRefName refName: String) -> SnapshotScope? {
        let components = refName.split(separator: "/")
        guard components.count >= 2 else { return nil }
        let scope = SnapshotScope(component: String(components[components.count - 2]))
        return scope.isValid ? scope : nil
    }

    /// 記録した参照からスナップショットを作る（比べるのにはコミットだけを使う）
    static func snapshot(_ reference: TurnSummaryRecord.SnapshotReference, kind: SnapshotKind) -> Snapshot? {
        guard let commit = ObjectID(hex: reference.commit), let scope = scope(ofRefName: reference.refName) else { return nil }
        return Snapshot(refName: reference.refName, commit: commit, kind: kind, scope: scope, excluded: [])
    }
}
