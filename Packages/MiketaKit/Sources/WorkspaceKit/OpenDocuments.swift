import Foundation
import GitKit
import Observation
import os

/// 復号した内容と指紋から、アプリのバッファ（`TextBuffer`）を持つテキスト文書を作る（設計 2.5、8.1）。
///
/// `TextBuffer` の実装（textStorage）はアプリにあるので、アプリが渡す。
public typealias TextDocumentFactory = @MainActor (DecodedText, DiskFingerprint) -> TextDocument

/// 開いている文書の一覧（設計 2.5。仕様 ED-01、ED-06、ED-10、FT-01、WS-05）。1 つの文書が 1 つのタブに当たる。
///
/// `WorkspaceSession` が 1 つ持ち、ファイルを開く要求（`FileOpenRequest`）の既定の受け手になる。
/// - 文書はパスで識別する。同じパスのタブは 1 つだけで、開く要求が来たらそのタブを選ぶ
/// - プレビュータブは多くても 1 つ。別のファイルをプレビューすると置き換わる。固定の要求、`pin(_:)`、
///   利用者の編集（`documentWasEdited(_:)`）で固定になる。そのため、プレビュータブは常に未編集である
/// - 文書は選ばれたときに、メインアクターの外で読んで復号する。閉じたタブの読み込みは止め、遅れて届いた結果は捨てる
@MainActor
@Observable
public final class OpenDocuments: FileOpenRequestHandling {
    /// 開く文書のサイズの上限の既定値（256 MiB）。巨大ファイルの扱い（ED-15、P1）までの暫定の守りで、
    /// メモリを使い果たしてほかのタブの編集を失わないためのもの（設計 2.5、11 章）
    public static let defaultMaximumFileSize: Int64 = 256 * 1024 * 1024

    /// タブの並び（先頭が左）
    public private(set) var documents: [OpenDocument] = []
    /// 選択中のタブ。`documents` が空なら nil
    public private(set) var selected: OpenDocument?
    /// 最後に求められた、エディタへフォーカスを移すこと（`FileOpenRequest.movesFocusToEditor`。T20）。
    /// UI が購読し、`serial` が新しくなったら、そのタブのエディタを最初の応答者にする
    public private(set) var editorFocusRequest: EditorFocusRequest?

    @ObservationIgnored let content: any FileContentAccessing
    @ObservationIgnored let maximumFileSize: Int64
    @ObservationIgnored let makeTextDocument: TextDocumentFactory
    /// 差分のタブの計算を受け持つ（T43。設計 2.5）。`WorkspaceSession` が設定する
    @ObservationIgnored public weak var diffLoader: (any DiffLoading)?
    /// 読み込みの Task（文書ごと）。`waitForPendingLoads()` が待つ
    @ObservationIgnored private var loadTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// 保存の列の最後の Task（文書ごと。T12）。次の保存はこれを待ってから始める
    @ObservationIgnored var saveTasks: [ObjectIdentifier: Task<DocumentSaveResult, Never>] = [:]
    /// ディスクとの照合の Task（文書ごと。T13）。同時に 1 つだけ
    @ObservationIgnored var diskCheckTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// 照合の途中に変化が届いた文書。終わった後にもう 1 回照合する
    @ObservationIgnored var diskRecheckRequests: Set<ObjectIdentifier> = []
    /// 自動保存の失敗の番号（T13）。失敗のたびに増える
    @ObservationIgnored var autosaveFailureSerial: UInt64 = 0
    /// ディスクとの比較（T51）と編集の提案（T68）の計算の Task（タブごと）
    @ObservationIgnored var diskComparisonTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// ターンの差分のタブ（T70）を読む口。`WorkspaceSession` が自分を入れる
    @ObservationIgnored public weak var turnChangeReader: (any TurnChangeReading)?
    /// 復元を保留しているターンの差分のタブ（T70。M12）。参照を確かめてから戻す
    @ObservationIgnored var pendingTurnChanges: [TurnChangeTabState] = []
    /// 戻していないターンの差分のタブがあるか（T70）
    public var hasPendingTurnChanges: Bool { !pendingTurnChanges.isEmpty }

    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.documents")

    /// - Parameters:
    ///   - content: ファイルを読むホスト
    ///   - maximumFileSize: 開く文書のサイズの上限。超えると `WorkspaceError.fileTooLarge` で開けなかったタブになる
    ///   - makeTextDocument: テキスト文書を作る（アプリのバッファを持たせる）
    public init(
        content: any FileContentAccessing,
        maximumFileSize: Int64 = OpenDocuments.defaultMaximumFileSize,
        makeTextDocument: @escaping TextDocumentFactory
    ) {
        self.content = content
        self.maximumFileSize = maximumFileSize
        self.makeTextDocument = makeTextDocument
    }

    /// プレビュータブ。多くても 1 つ
    public var preview: OpenDocument? {
        documents.first { $0.isPreview }
    }

    /// `path` のファイルを開いているエディタのタブ（差分のタブは含めない）
    public func document(at path: WorkspacePath) -> OpenDocument? {
        documents.first { $0.kind == .file && $0.path == path }
    }

    /// `path`（ワークスペースの中）の差分のタブ（T43）
    public func diffDocument(at path: WorkspacePath) -> OpenDocument? {
        diffDocument(at: .workspace(path))
    }

    /// `location` の差分のタブ（T55。ワークスペースの外のタブも引ける）
    public func diffDocument(at location: DiffTabLocation) -> OpenDocument? {
        documents.first { $0.diffLocation == location }
    }

    // MARK: - 開く（仕様 ED-10、FT-01）

    /// ファイルを開いて、そのタブを選ぶ。
    ///
    /// - 開いていれば、そのタブを選ぶ（固定の要求なら固定にする）。読めなかったタブは読み直す
    /// - 開いていないファイルのプレビューは、プレビュータブを同じ位置で置き換える（なければ作る）
    /// - 固定は新しいタブを作る。新しいタブは選択中のタブの右に入れる
    @discardableResult
    public func open(_ path: WorkspacePath, presentation: FileOpenRequest.Presentation) -> OpenDocument {
        if let existing = document(at: path) {
            if presentation == .pinned {
                existing.isPreview = false
            }
            if case .failed = existing.content {
                existing.content = .notLoaded
            }
            select(existing)
            return existing
        }
        let document = OpenDocument(path: path, isPreview: presentation == .preview)
        insert(document, presentation: presentation)
        select(document)
        return document
    }

    /// 差分のタブを開いて選ぶ（T43。設計 2.5 の「差分のタブ」）。
    ///
    /// 差分のタブはパスごとに 1 つで、エディタのタブとは別に開く。開いていれば、そのタブを選んで比較対象を変える
    /// （固定の要求なら固定にする）。プレビュー・固定の規則はエディタのタブと同じで、プレビュータブを共有する
    @discardableResult
    public func openDiff(_ path: WorkspacePath, comparison: DiffComparison, presentation: FileOpenRequest.Presentation) -> OpenDocument {
        openDiff(.workspace(path), comparison: comparison, presentation: presentation)
    }

    /// 差分のタブを開いて選ぶ。ワークスペースの外のファイル（T55。計画 2 の K6）はリポジトリのパスで開く。
    /// 規則は `openDiff(_:comparison:presentation:)`（ワークスペースのパス）と同じ
    @discardableResult
    public func openDiff(_ location: DiffTabLocation, comparison: DiffComparison, presentation: FileOpenRequest.Presentation) -> OpenDocument {
        if let existing = diffDocument(at: location) {
            if presentation == .pinned {
                existing.isPreview = false
            }
            if let diff = existing.diff, case .failed = diff.content {
                diff.content = .notLoaded
            }
            resetComparison(comparison, of: existing)
            select(existing)
            return existing
        }
        let document = OpenDocument(location: location, isPreview: presentation == .preview, comparison: comparison)
        insert(document, presentation: presentation)
        select(document)
        return document
    }

    /// 差分のタブの比較対象を変える（タブの中の切り替え）。計算し直す
    public func setComparison(_ comparison: DiffComparison, of document: OpenDocument) {
        guard contains(document), resetComparison(comparison, of: document), selected === document else { return }
        diffLoader?.loadDiff(of: document)
    }

    /// 比較対象を変え、計算を止めて未計算に戻す。変えたら true。ディスクとの比較のタブ（T51）は比較対象を持たないので変えない
    @discardableResult
    private func resetComparison(_ comparison: DiffComparison, of document: OpenDocument) -> Bool {
        guard document.kind == .diff, let diff = document.diff, diff.comparison != comparison else { return false }
        diffLoader?.cancelDiff(of: document)
        diff.comparison = comparison
        diff.allowsLargeFile = false
        diff.content = .notLoaded
        return true
    }

    /// 差分を計算し直す（選んだ変更の操作で、計算した後にインデックスか作業ツリーが変わっていたとき。T46）
    public func reloadDiff(_ document: OpenDocument) {
        guard contains(document), document.diff != nil else { return }
        loadDiffContent(of: document)
    }

    /// 閾値を超えた差分を計算する（「差分を表示」。計画 2 の K10）
    public func showLargeDiff(_ document: OpenDocument) {
        guard contains(document), let diff = document.diff, !diff.allowsLargeFile else { return }
        diff.allowsLargeFile = true
        loadDiffContent(of: document)
    }

    /// 差分を出すタブの中身を計算する。Git の差分は `diffLoader` に、ディスクとの比較（T51）は自分で計算する
    private func loadDiffContent(of document: OpenDocument) {
        switch document.kind {
        case .diff: diffLoader?.loadDiff(of: document)
        case .diskComparison: loadDiskComparison(document)
        case .proposal: loadProposal(document)
        case .turnChange: loadTurnChange(document, force: true)
        case .file: break
        }
    }

    /// 差分を出すタブの計算を止める
    private func cancelDiffContent(of document: OpenDocument) {
        switch document.kind {
        case .diff: diffLoader?.cancelDiff(of: document)
        case .diskComparison, .proposal, .turnChange: cancelDiskComparison(document)
        case .file: break
        }
    }

    /// 作業ツリーかインデックスが変わった（リポジトリの状態を読み直した）。選択中の差分のタブはすぐに計算し直し、
    /// ほかの差分のタブは選ばれたときに計算する。計算し直す間は前の内容を見せたままにする。
    /// ディスクとの比較のタブ（T51）は Git に依存しないので対象にしない。ターンの差分のタブ（T70）は、内容は変わらないが
    /// 採否の前提（T73）が作業ツリーとインデックスで変わるので対象にする
    public func invalidateDiffs() {
        for document in documents where document.kind == .diff || document.kind == .turnChange {
            guard let diff = document.diff else { continue }
            if selected === document {
                loadDiffContent(of: document)
            } else if !diff.isNotLoaded {
                cancelDiffContent(of: document)
                diff.content = .notLoaded
            }
        }
    }

    /// 復元を保留したタブ（T70）を位置 `index`（今の並びに収める）に戻す
    func insertRestored(_ document: OpenDocument, at index: Int) {
        documents.insert(document, at: min(max(index, 0), documents.count))
    }

    /// 新しいタブを並びに入れる。プレビューは今のプレビュータブを同じ位置で置き換える（なければ選択中の右に入れる）
    func insert(_ document: OpenDocument, presentation: FileOpenRequest.Presentation) {
        if presentation == .preview, let old = preview, old.hasUnsavedChanges || old.isSaving {
            // 規則の外の守り（T12）: 未保存の変更があるプレビューは置き換えずに固定にし、新しいプレビュータブを作る
            old.isPreview = false
            let index = documents.firstIndex { $0 === old }.map { $0 + 1 }
            documents.insert(document, at: index ?? documents.endIndex)
        } else if presentation == .preview, let old = preview, let index = documents.firstIndex(where: { $0 === old }) {
            // プレビューは未編集（編集すれば固定になる）なので、置き換えて破棄してよい
            documents[index] = document
            discard(old)
        } else {
            let index = selected.flatMap { selected in documents.firstIndex { $0 === selected } }.map { $0 + 1 }
            documents.insert(document, at: index ?? documents.endIndex)
        }
    }

    public func handleOpenRequest(_ request: FileOpenRequest) {
        let document = open(request.path, presentation: request.presentation)
        if request.movesFocusToEditor || request.line != nil {
            editorFocusRequest = EditorFocusRequest(
                document: document,
                serial: (editorFocusRequest?.serial ?? 0) &+ 1,
                line: request.line,
                column: request.line == nil ? nil : request.column
            )
        }
    }

    // MARK: - 選ぶ

    /// タブを選ぶ。まだ読んでいなければ読み始める。ディスクとの比較のタブ（T51）は、選ぶたびに計算する
    /// （エディタのバッファは、このタブが選ばれていない間に変わるため）
    public func select(_ document: OpenDocument) {
        guard contains(document) else { return }
        if selected !== document {
            selected = document
        }
        if document.kind == .diskComparison {
            loadDiskComparison(document)
        } else if document.kind == .proposal {
            // ディスクは、このタブが選ばれていない間にも変わるので、選ぶたびに計算する
            loadProposal(document)
        } else if document.kind == .turnChange {
            // スナップショットは変わらないので、まだ読んでいなければ計算する
            loadTurnChange(document)
        } else if let diff = document.diff {
            if diff.isNotLoaded {
                diffLoader?.loadDiff(of: document)
            }
        } else if case .notLoaded = document.content {
            load(document)
        }
    }

    /// 右隣のタブを選ぶ。右端では左端へ回る
    public func selectNext() {
        selectAdjacent(offset: 1)
    }

    /// 左隣のタブを選ぶ。左端では右端へ回る
    public func selectPrevious() {
        selectAdjacent(offset: -1)
    }

    private func selectAdjacent(offset: Int) {
        guard !documents.isEmpty else { return }
        let current = selected.flatMap { selected in documents.firstIndex { $0 === selected } } ?? 0
        let count = documents.count
        select(documents[((current + offset) % count + count) % count])
    }

    // MARK: - プレビューと固定（仕様 ED-10）

    /// プレビュータブを固定にする（タブのダブルクリック）。固定のタブなら何もしない
    public func pin(_ document: OpenDocument) {
        guard contains(document), document.isPreview else { return }
        document.isPreview = false
    }

    /// 利用者が文書を編集したことを知らせる（入力、ペースト、置換、IME の変換、アンドゥ）。プレビューなら固定にする。
    /// 同じパスのディスクとの比較のタブ（T51）を計算し直す。自動の再読み込み（T13）では呼ばない
    public func documentWasEdited(_ document: OpenDocument) {
        pin(document)
        if document.kind == .file {
            refreshDiskComparison(at: document.path)
        }
    }

    // MARK: - 閉じる

    /// タブを確かめずに閉じ、読み込みを止める。未保存の確認は T12 の UI が呼ぶ前に行う。
    /// 選択中のタブを閉じたら、右隣を、なければ左隣を選ぶ。エディタのタブを閉じたら、同じパスのディスクとの比較のタブ
    /// （T51）を先に閉じる（比べる本文がなくなるため）
    public func close(_ document: OpenDocument) {
        guard contains(document) else { return }
        if document.kind == .file, let comparison = diskComparisonDocument(at: document.path) {
            close(comparison)
        }
        guard let index = documents.firstIndex(where: { $0 === document }) else { return }
        documents.remove(at: index)
        if selected === document {
            if documents.isEmpty {
                selected = nil
            } else {
                selected = nil
                select(documents[min(index, documents.count - 1)])
            }
        }
        discard(document)
    }

    /// 一覧から外した文書の読み込みを止める
    private func discard(_ document: OpenDocument) {
        cancelDiffContent(of: document)
        document.isClosed = true
        document.loadGeneration += 1
        loadTasks.removeValue(forKey: ObjectIdentifier(document))?.cancel()
    }

    /// 読み込みとディスクとの照合をすべて止める（セッションの終了）
    public func cancelLoading() {
        for document in documents {
            if let diff = document.diff {
                cancelDiffContent(of: document)
                if case .loading = diff.content {
                    diff.content = .notLoaded
                }
            }
            document.loadGeneration += 1
            document.needsDiskCheckAfterLoad = false
            if case .loading = document.content {
                document.content = .notLoaded
            }
        }
        for task in loadTasks.values {
            task.cancel()
        }
        loadTasks.removeAll()
        cancelDiskChecks()
    }

    /// 読み込みが落ち着くまで待つ（テスト用）
    public func waitForPendingLoads() async {
        while let (key, task) = loadTasks.first {
            await task.value
            // 結果を捨てた読み込みも、待ち終えたら外す
            if loadTasks[key] == task {
                loadTasks[key] = nil
            }
        }
    }

    // MARK: - 名前変更・移動（T14、T15。設計 2.5、3.4）

    /// `paths` のどれか自身か配下を開いているエディタの文書（タブの並び順）。差分のタブは含めない
    public func documents(affectedBy paths: some Sequence<WorkspacePath>) -> [OpenDocument] {
        let paths = Array(paths)
        return documents.filter { document in
            document.kind == .file && paths.contains { document.path.isSelfOrDescendant(of: $0) }
        }
    }

    /// アプリ内の名前変更・移動の結果で、開いている文書のパスを付け替える。付け替えた文書を返す。
    ///
    /// - 同じオブジェクトのまま `path` を変えるので、タブ、エディタ、未保存の状態、アンドゥの履歴は残る
    /// - 付け替えた文書は、新しいパスでディスクと照合し直す（元のパスの変化で `.missing` になっていても `.present` に戻る）。
    ///   読み込み中の文書は、新しいパスで読み直す
    /// - 移動先を開いていた別の文書（ディスク上にない古いタブ）は、未保存の変更がなければ閉じる（同じパスのタブを 2 つにしない）
    /// - 差分のタブ（T43）も付け替え、新しいパスで計算し直す
    /// - 動かす前の保存の待ちは呼び出し側（`WorkspaceSession.moveItem(at:to:)`）が行う
    @discardableResult
    public func relocate(for move: PathMove) -> [OpenDocument] {
        // ワークスペースの外の差分のタブ（T55）はワークスペースのパスを持たないので付け替えない
        // 編集の提案のタブ（T68）は付け替えない（CLI が書くのは要求のパスのため）
        let moving = documents.filter {
            $0.outsideWorkspacePath == nil && $0.kind != .proposal && $0.kind != .turnChange && move.relocated($0.path) != nil
        }
        guard !moving.isEmpty else { return [] }
        let destinations = Set(moving.compactMap { document in move.relocated(document.path).map { TabKey(path: $0, kind: document.kind) } })
        let stale = documents.filter { document in
            destinations.contains(TabKey(path: document.path, kind: document.kind)) && !moving.contains { $0 === document }
        }
        for document in stale where !document.hasUnsavedChanges && !document.isSaving {
            close(document)
        }
        // パスをすべて付け替えてから読み直す。ディスクとの比較は同じパスのエディタのタブを探すので、
        // 一覧でエディタより前にあっても、エディタの付け替えを済ませてから計算する
        let relocated = moving.compactMap { document in move.relocated(document.path).map { (document, $0) } }
        for (document, destination) in relocated {
            document.path = destination
            if let diff = document.diff {
                cancelDiffContent(of: document)
                diff.content = .notLoaded
            }
        }
        for (document, _) in relocated {
            if document.diff != nil {
                if selected === document {
                    loadDiffContent(of: document)
                }
            } else if case .loading = document.content {
                load(document)
            } else {
                requestDiskCheck(document)
            }
        }
        return moving
    }

    private func contains(_ document: OpenDocument) -> Bool {
        documents.contains { $0 === document }
    }

    /// タブの識別（パスと種類）
    struct TabKey: Hashable {
        var path: WorkspacePath
        var kind: OpenDocumentKind
    }

    // MARK: - 読み込み（仕様 NFR-04、設計 2.5）

    private func load(_ document: OpenDocument) {
        document.loadGeneration += 1
        let generation = document.loadGeneration
        document.content = .loading
        let key = ObjectIdentifier(document)
        loadTasks[key]?.cancel()
        let path = document.path
        let content = content
        let maximumFileSize = maximumFileSize
        loadTasks[key] = Task { [weak self, weak document] in
            let outcome = await Self.read(path, from: content, maximumFileSize: maximumFileSize)
            // 閉じたタブ、読み直しを始めたタブ、止めた読み込みの結果は捨てる
            guard let self, let document, document.loadGeneration == generation else { return }
            self.loadTasks[key] = nil
            if !document.isClosed, !Task.isCancelled {
                self.apply(outcome, to: document)
                // 読んでいる間に届いた変化は、読んだ内容と照合する（T13）
                if document.needsDiskCheckAfterLoad {
                    document.needsDiskCheckAfterLoad = false
                    self.requestDiskCheck(document)
                }
            }
        }
    }

    func apply(_ outcome: LoadOutcome, to document: OpenDocument) {
        switch outcome {
        case .decoded(.text(let decoded), let fingerprint):
            document.content = .text(makeTextDocument(decoded, fingerprint))
        case .decoded(.binary, _):
            document.content = .binary
        case .decoded(.undecodable, _):
            document.content = .undecodable
        case .failed(let error):
            Self.logger.error("Could not open a document: \(String(describing: error), privacy: .private)")
            document.content = .failed(error)
        case .cancelled:
            document.content = .notLoaded
        }
    }

    enum LoadOutcome: Sendable {
        case decoded(DecodedFile, DiskFingerprint)
        case failed(WorkspaceError)
        case cancelled
    }

    /// 読んで復号し、指紋を求める。メインアクターの外で動く
    @concurrent
    nonisolated static func read(
        _ path: WorkspacePath,
        from content: any FileContentAccessing,
        maximumFileSize: Int64
    ) async -> LoadOutcome {
        do {
            let contents = try await content.readFile(at: path, maxSize: maximumFileSize)
            let decoded = try await TextFileDecoder.decode(contents.data)
            try Task.checkCancellation()
            return .decoded(decoded, DiskFingerprint(contents: contents.data, stamp: contents.stamp))
        } catch is CancellationError {
            return .cancelled
        } catch let error as WorkspaceError {
            return .failed(error)
        } catch {
            return .failed(.fileSystemFailed(path, errno: EIO))
        }
    }

    // MARK: - 状態の保存と復元（仕様 WS-05、設計 7.2）

    /// 保存する状態（タブの並び、選択中のタブ、プレビューか固定か、カーソルとスクロールの位置）。
    /// ディスクとの比較のタブ（T51）は保存せず、それが選択中なら同じパスのエディタのタブを選択中とする
    public var state: OpenDocumentsState {
        let selection: OpenDocument? = switch selected?.kind {
        case .diskComparison: selected.flatMap { document(at: $0.path) }
        case .proposal, .turnChange: nil
        default: selected
        }
        // ターンの差分のタブ（T70）は、並びの位置とともに別に持つ。復元を保留しているものもそのまま含める
        var turnChanges: [TurnChangeTabState] = []
        for (index, document) in documents.enumerated() {
            guard document.kind == .turnChange, let target = document.turnChange else { continue }
            turnChanges.append(TurnChangeTabState(
                index: index, isPreview: document.isPreview, isSelected: selected === document, target: target,
                repositoryPath: document.outsideWorkspacePath, path: document.outsideWorkspacePath == nil ? document.path : nil
            ))
        }
        turnChanges += pendingTurnChanges
        var state = OpenDocumentsState(
            tabs: documents.filter { $0.kind != .diskComparison && $0.kind != .proposal && $0.kind != .turnChange }.map { document in
                if let repositoryPath = document.outsideWorkspacePath, let comparison = document.diff?.comparison {
                    // ワークスペースの外の差分のタブ（T55）
                    OpenDocumentTabState(repositoryPath: repositoryPath, isPreview: document.isPreview, diff: comparison)
                } else {
                    OpenDocumentTabState(
                        path: document.path, isPreview: document.isPreview, viewState: document.viewState, diff: document.diff?.comparison
                    )
                }
            },
            selectedPath: selection?.outsideWorkspacePath == nil ? selection?.path : nil,
            selectedIsDiff: selection?.kind == .diff,
            selectedRepositoryPath: selection?.outsideWorkspacePath
        )
        state.turnChanges = turnChanges
        return state
    }

    /// 保存した状態からタブを復元する。一覧が空のときだけ働く。
    ///
    /// 各タブのファイルの存在をホストで確かめ（内容は読まない）、存在しないものと通常のファイルでなくなったものを除く。
    /// 選択中のタブだけを読み始め、ほかのタブは選ばれたときに読む。選択中のタブが除かれたら、保存した並びで次にあった
    /// タブを、なければ最後のタブを選ぶ。
    public func restore(_ state: OpenDocumentsState) async {
        guard documents.isEmpty else { return }
        // ターンの差分のタブ（T70）は、リポジトリを読んで参照を確かめてから戻す（`restorePendingTurnChanges()`。M12）
        pendingTurnChanges = state.turnChanges
        // 存在の確認（保存した並びの位置とともに残す）
        var kept: [(savedIndex: Int, tab: OpenDocumentTabState)] = []
        for (savedIndex, tab) in state.tabs.enumerated() {
            // 差分のタブは、ファイルがなくても復元する（削除した変更も差分になる。T43）
            if tab.diff == nil {
                guard await exists(tab.path) else { continue }
            }
            if Task.isCancelled { return }
            kept.append((savedIndex, tab))
        }
        // 復元を待つ間に開かれたタブがあれば、そちらを優先する
        guard documents.isEmpty, !kept.isEmpty else { return }
        var hasPreview = false
        documents = kept.map { entry in
            let isPreview = entry.tab.isPreview && !hasPreview
            hasPreview = hasPreview || isPreview
            let document = if let location = entry.tab.diffLocation, let comparison = entry.tab.diff {
                OpenDocument(location: location, isPreview: isPreview, comparison: comparison)
            } else {
                OpenDocument(path: entry.tab.path, isPreview: isPreview)
            }
            document.viewState = entry.tab.viewState
            return document
        }
        // 選択中のタブ。除かれていたら、保存した並びで次にあったタブを、なければ最後のタブを選ぶ
        let savedSelection = state.selectedIndex ?? 0
        let position = kept.firstIndex { $0.savedIndex >= savedSelection } ?? kept.count - 1
        select(documents[position])
    }

    /// 復元するタブのファイルがあるか。権限などそのほかのエラーは残す（選んだときに読めなかった表示を出す）
    private func exists(_ path: WorkspacePath) async -> Bool {
        do {
            return try await content.stamp(at: path) != nil
        } catch WorkspaceError.notARegularFile {
            return false
        } catch {
            return true
        }
    }
}

/// 開いている文書（タブ。設計 2.5）。同一性がそのまま 1 つのタブで、パスが変わっても（T14 の付け替え）同じオブジェクト。
@MainActor
@Observable
public final class OpenDocument {
    /// ファイルのパス。文書はパスで識別する（アトミックな保存で inode が変わるため）
    public internal(set) var path: WorkspacePath
    /// プレビュータブか（仕様 ED-10）
    public internal(set) var isPreview: Bool
    /// 中身
    public internal(set) var content: OpenDocumentContent = .notLoaded
    /// カーソルとスクロールの位置。エディタが記録し、状態の保存（WS-05）に使う
    public internal(set) var viewState: TextViewState?
    /// 保存の途中か、待っている保存がある（T12）
    public internal(set) var isSaving = false
    /// ディスクとの関係（T13）。衝突とディスク上にないは、タブのタイトルとバナーに出す
    public internal(set) var diskStatus: DiskStatus = .present
    /// 最後の自動保存の失敗（T13）。保存が成功したら nil。表せない文字と書けなかったときだけ（衝突とディスク上にないは `diskStatus`）
    public internal(set) var autosaveFailure: AutosaveFailure?

    /// 一覧から外した（閉じた）。閉じる流れと保存が、待っている間に閉じられたかを見る（T12）
    @ObservationIgnored public internal(set) var isClosed = false
    /// 読み込みの世代。読み直しと閉じるときに進め、古い結果を捨てる
    @ObservationIgnored var loadGeneration: UInt64 = 0
    /// 読んでいる間に変化が届いた。読み終えたら照合する（T13）
    @ObservationIgnored var needsDiskCheckAfterLoad = false
    /// タブの種類（T43）
    public let kind: OpenDocumentKind
    /// 差分のタブの状態。`kind` が `.diff` のときだけ（T43）
    public let diff: DiffDocument?
    /// 編集の提案のタブ（T68）の提案。ほかの文書では nil
    public let proposal: EditProposal?
    /// ターンの差分のタブ（T70）が比べるもの。ほかの文書では nil
    public let turnChange: TurnChangeTarget?
    /// ワークスペースの外の差分のタブ（T55）のリポジトリのパス。ほかの文書では nil。
    ///
    /// このタブの `path` は `.root` にする。ルートはどのタブにもならないので、ワークスペースのパスで文書を探す処理
    /// （`document(at:)`、外部変更、名前変更・移動の付け替え）はこのタブに結び付かない（設計 2.5）
    public let outsideWorkspacePath: RepoPath?

    /// - Parameter comparison: 差分のタブなら比較対象。nil ならエディタのタブ
    convenience init(path: WorkspacePath, isPreview: Bool, comparison: DiffComparison? = nil) {
        self.init(path: path, isPreview: isPreview, kind: comparison == nil ? .file : .diff, comparison: comparison)
    }

    /// 差分のタブ（T55）。ワークスペースの外ならリポジトリのパスで持つ
    convenience init(location: DiffTabLocation, isPreview: Bool, comparison: DiffComparison) {
        switch location {
        case .workspace(let path):
            self.init(path: path, isPreview: isPreview, kind: .diff, comparison: comparison)
        case .outsideWorkspace(let repoPath):
            self.init(path: .root, isPreview: isPreview, kind: .diff, comparison: comparison, outsideWorkspacePath: repoPath)
        }
    }

    /// - Parameter comparison: Git の差分のタブ（`.diff`）の比較対象。ほかの種類では nil
    init(path: WorkspacePath, isPreview: Bool, kind: OpenDocumentKind, comparison: DiffComparison? = nil, outsideWorkspacePath: RepoPath? = nil) {
        precondition(outsideWorkspacePath == nil || kind == .diff, "ワークスペースの外に開けるのは差分のタブだけ")
        turnChange = nil
        self.path = path
        self.isPreview = isPreview
        self.kind = kind
        self.outsideWorkspacePath = outsideWorkspacePath
        proposal = nil
        diff = kind.showsDiff ? DiffDocument(comparison: comparison) : nil
    }

    /// 編集の提案のタブ（T68）。固定で開く
    init(proposal: EditProposal) {
        path = proposal.path
        isPreview = false
        kind = .proposal
        outsideWorkspacePath = nil
        self.proposal = proposal
        turnChange = nil
        diff = DiffDocument(comparison: nil)
    }

    /// ターンの差分のタブ（T70）。ワークスペースの外のファイルはリポジトリのパスで持つ（`path` は `.root`）
    init(turnChange: TurnChangeTarget, location: DiffTabLocation, isPreview: Bool) {
        switch location {
        case .workspace(let path):
            self.path = path
            outsideWorkspacePath = nil
        case .outsideWorkspace(let repoPath):
            path = .root
            outsideWorkspacePath = repoPath
        }
        self.isPreview = isPreview
        kind = .turnChange
        proposal = nil
        self.turnChange = turnChange
        diff = DiffDocument(comparison: nil)
    }

    /// ファイルの名前（パスの最後の要素）
    public var name: String {
        outsideWorkspacePath.map(DiffTabLocation.name(of:)) ?? path.name
    }

    /// Git の差分のタブ（`.diff`）が指すファイル（T55）。ほかの種類では nil
    public var diffLocation: DiffTabLocation? {
        guard kind == .diff else { return nil }
        return outsideWorkspacePath.map(DiffTabLocation.outsideWorkspace) ?? .workspace(path)
    }

    /// 表示するパス（タブのツールチップ、差分の見出し）。ワークスペースの外の差分のタブはリポジトリのパス、
    /// ほかはワークスペースの相対パス
    public var displayPath: String {
        outsideWorkspacePath?.string ?? path.description
    }

    /// テキストとして読めた文書。ほかの中身なら nil
    public var textDocument: TextDocument? {
        if case .text(let document) = content { document } else { nil }
    }

    /// 未保存の変更があるか（T12）。テキストでない文書は常に false
    public var hasUnsavedChanges: Bool {
        textDocument?.hasUnsavedChanges ?? false
    }

    /// カーソルとスクロールの位置を記録する。同じ値なら何もしない（保存の予約を増やさない）
    public func recordViewState(_ state: TextViewState) {
        guard viewState != state else { return }
        viewState = state
    }
}

/// 開いている文書の中身（設計 2.5）
public enum OpenDocumentContent {
    /// 復元したタブで、まだ選ばれていない（選ばれたときに読む）
    case notLoaded
    /// 読んでいる
    case loading
    /// テキストとして読めた
    case text(TextDocument)
    /// バイナリ。テキストとして開かない（仕様 ED-06）
    case binary
    /// 対応するどのエンコーディングでも読めない（見せ方は計画 8.3 の G1。暫定）
    case undecodable
    /// 読めなかった（存在しない、権限、上限を超えた、通常のファイルでない）
    case failed(WorkspaceError)
}

/// 開いた文書のエディタへフォーカスを移すことの求め（T20、設計 2.5）
@MainActor
public struct EditorFocusRequest {
    /// フォーカスを移す文書
    public let document: OpenDocument
    /// 求めるたびに増える番号。UI は前に処理した番号と比べる
    public let serial: UInt64
    /// 挿入位置を置く行（1 始まり）。nil なら挿入位置を変えない（T65）
    public let line: Int?
    /// 挿入位置を置く桁（1 始まり。UTF-16 の単位）
    public let column: Int?

    public init(document: OpenDocument, serial: UInt64, line: Int? = nil, column: Int? = nil) {
        self.document = document
        self.serial = serial
        self.line = line
        self.column = column
    }
}
