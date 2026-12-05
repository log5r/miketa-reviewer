import AgentKit
import DiffCore
import Foundation
import GitKit

// ターンの差分のタブ（T70。設計 2.5 の「ターンの差分のタブ」。仕様 AG-13、DF-19、RV-01。計画 3 の M12、N8）

/// ターンの差分のタブが比べるもの
public struct TurnChangeTarget: Codable, Sendable, Hashable {
    public enum Scope: Codable, Sendable, Hashable {
        /// このターンでの変更
        case turn(TurnID)
        /// このセッション全体の変更（最初のターンの開始時と最後のターンの終了時）
        case session
    }

    public var scope: Scope
    /// 旧側のスナップショット
    public var start: TurnSummaryRecord.SnapshotReference
    /// 新側のスナップショット
    public var end: TurnSummaryRecord.SnapshotReference
    /// 変更されたファイル。並びは次・前のファイルの順
    public var files: [TurnSummaryRecord.ChangedFile]
    /// このタブのファイル
    public var file: TurnSummaryRecord.ChangedFile

    public init(
        scope: Scope,
        start: TurnSummaryRecord.SnapshotReference,
        end: TurnSummaryRecord.SnapshotReference,
        files: [TurnSummaryRecord.ChangedFile],
        file: TurnSummaryRecord.ChangedFile
    ) {
        self.scope = scope
        self.start = start
        self.end = end
        self.files = files
        self.file = file
    }

    /// 同じ比較の別のファイル
    public func with(file: TurnSummaryRecord.ChangedFile) -> TurnChangeTarget {
        var target = self
        target.file = file
        return target
    }

    /// 隣のファイル（次・前のファイル。DF-06）。端なら nil
    public func adjacentFile(_ direction: DiffNavigationDirection) -> TurnSummaryRecord.ChangedFile? {
        guard let index = files.firstIndex(of: file) else { return nil }
        let next = direction == .next ? index + 1 : index - 1
        return files.indices.contains(next) ? files[next] : nil
    }

    /// 同じタブか（比較の範囲、両端、ファイルのパスが同じ）
    func isSameTab(as other: TurnChangeTarget) -> Bool {
        scope == other.scope && start == other.start && end == other.end && file.path == other.file.path
    }

    /// 新側のパス（削除では前のパス）
    public var path: RepoPath { RepoPath(file.path) }

    /// 旧側のパス。追加では nil
    public var oldPath: RepoPath? {
        switch file.kind {
        case .added: nil
        case .renamed, .copied: RepoPath(file.oldPath ?? file.path)
        case .modified, .deleted, .typeChanged: RepoPath(file.path)
        }
    }

    /// 新側があるか（削除ではない）
    public var hasNewSide: Bool { file.kind != .deleted }

    /// 会話のターンの要約の両端（このターン）。記録がなければ nil
    public static func turn(_ summary: TurnSummaryRecord, file: TurnSummaryRecord.ChangedFile) -> TurnChangeTarget? {
        guard let start = summary.start, let end = summary.end, case .compared(let files) = summary.comparison else { return nil }
        return TurnChangeTarget(scope: .turn(summary.turn), start: start, end: end, files: files, file: file)
    }

    /// セッション全体の両端（開始時の記録がある最初の要約の `start` と、終了時の記録がある最後の要約の `end`）。
    /// どちらかがなければ nil
    public static func sessionBounds(of summaries: [TurnSummaryRecord])
        -> (start: TurnSummaryRecord.SnapshotReference, end: TurnSummaryRecord.SnapshotReference)? {
        guard let start = summaries.lazy.compactMap(\.start).first, let end = summaries.reversed().lazy.compactMap(\.end).first else {
            return nil
        }
        return (start, end)
    }
}

/// ターンの差分の内容を読む口（設計 2.5）。`WorkspaceSession` が実装する
@MainActor
public protocol TurnChangeReading: AnyObject {
    /// 両側の内容を読む
    func readTurnChange(_ target: TurnChangeTarget) async throws -> TurnChangeComputer.Input
    /// 2 つのスナップショットの間で変わったファイル（セッション全体）
    func turnChanges(
        from start: TurnSummaryRecord.SnapshotReference,
        to end: TurnSummaryRecord.SnapshotReference
    ) async throws -> [TurnSummaryRecord.ChangedFile]
    /// `refNames` のうち、今もある参照。確かめられない（リポジトリを開けていない）なら nil
    func existingSnapshots(_ refNames: Set<String>) async -> Set<String>?
    /// タブの指す先。ワークスペースの中ならワークスペースのパス、外ならリポジトリのパス。リポジトリを読んでいなければ nil
    func turnChangeLocation(for target: TurnChangeTarget) -> DiffTabLocation?
    /// 採否（T73）の前提。今の作業ツリー対インデックスの両側を読み、`TurnChangeReview.basis` で確かめる。
    /// 読み替えられない（リポジトリを読んでいない、条件を満たさない）なら nil
    func reviewBasis(for target: TurnChangeTarget, turn: TurnChangeComputer.Input) async throws -> DiffEditBasis?
}

/// ターンの差分での採否の読み替え（T73。設計 2.5 の「ターンの差分のタブ」の「採否」。仕様 RV-03。計画 3 の M4）
public enum TurnChangeReview {
    /// ターンの差分の両側が、今の作業ツリー対インデックスの両側とバイト列で同じ（作業ツリーがターンの終了時と、インデックスが
    /// 開始時と同じ）なら、作業ツリー対インデックスの前提を返す。両側が同じなので、行の番号とハンクはそのまま使える。
    /// 名前変更とコピー、サブモジュール、状態の項目が競合か無視なら nil
    public static func basis(turn: TurnChangeComputer.Input, workingTree: DiffTabComputer.Input) -> DiffEditBasis? {
        guard workingTree.comparison == .workingTreeToIndex, turn.renamedFrom == nil,
              turn.oldMode != .submodule, turn.newMode != .submodule,
              turn.old == workingTree.old, turn.new == workingTree.new
        else { return nil }
        return DiffEditBasis.make(
            entry: workingTree.entry, comparison: .workingTreeToIndex,
            oldExists: workingTree.old != nil, newExists: workingTree.new != nil
        )
    }
}

/// 2 つのスナップショットのファイルの内容を比べる。git は使わない
public enum TurnChangeComputer {
    public struct Input: Sendable {
        /// 旧側の内容。ない（追加、サブモジュール）なら nil
        public var old: Data?
        /// 新側の内容。ない（削除、サブモジュール）なら nil
        public var new: Data?
        /// 名前変更の元
        public var renamedFrom: RepoPath?
        /// 名前変更の似ている度合い（%）。分からなければ nil
        public var similarity: Int?
        /// 両側のツリーの項目のモード。ない側は `.none`
        public var oldMode: FileMode
        public var newMode: FileMode
        /// 両側のツリーの項目のオブジェクト（サブモジュールではコミット）。ない側は nil
        public var oldID: ObjectID?
        public var newID: ObjectID?
        /// 閾値を超えても計算する（「差分を表示」）
        public var allowsLargeFile: Bool

        public init(
            old: Data?,
            new: Data?,
            renamedFrom: RepoPath? = nil,
            similarity: Int? = nil,
            oldMode: FileMode = .none,
            newMode: FileMode = .none,
            oldID: ObjectID? = nil,
            newID: ObjectID? = nil,
            allowsLargeFile: Bool = false
        ) {
            self.old = old
            self.new = new
            self.renamedFrom = renamedFrom
            self.similarity = similarity
            self.oldMode = oldMode
            self.newMode = newMode
            self.oldID = oldID
            self.newID = newID
            self.allowsLargeFile = allowsLargeFile
        }
    }

    /// 比べる。内容の比べ方と閾値と注記は Git の差分のタブと同じ。モードの変化は注記にし、サブモジュールはポインタの
    /// 変化（コミット）を出す。作業ツリーを含まないので行の操作の前提は作らない。メインアクターの外で動く
    @concurrent
    public static func compute(_ input: Input, options: LineDiffOptions = .init()) async throws -> DiffTabContent {
        var notes: [DiffNote] = []
        if let renamedFrom = input.renamedFrom {
            notes.append(.renamed(from: renamedFrom, similarity: input.similarity))
        }
        if input.oldMode != .none, input.newMode != .none, input.oldMode != input.newMode {
            notes.append(.modeChanged(old: input.oldMode, new: input.newMode))
        }
        if input.oldMode == .submodule || input.newMode == .submodule {
            let old = input.oldMode == .submodule ? input.oldID.flatMap { $0.isZero ? nil : $0 } : nil
            let new = input.newMode == .submodule ? input.newID.flatMap { $0.isZero ? nil : $0 } : nil
            return DiffTabContent(body: .submodule(old: old, new: new, workingTreeChanged: false), notes: notes)
        }
        var content = try await DiffTabComputer.compute(
            DiffTabComputer.Input(old: input.old, new: input.new, entry: nil, comparison: .indexToHead, allowsLargeFile: input.allowsLargeFile),
            options: options
        )
        content.editBasis = nil
        content.notes = notes + content.notes
        return content
    }
}

extension OpenDocuments {
    /// ターンの差分のタブ
    public func turnChangeDocument(for target: TurnChangeTarget) -> OpenDocument? {
        documents.first { document in
            document.kind == .turnChange && document.turnChange.map { $0.isSameTab(as: target) } == true
        }
    }

    /// ターンの差分のタブを開いて選ぶ。開いていればそのタブを選ぶ。開き方は Git の差分のタブと同じ
    @discardableResult
    public func openTurnChange(
        _ target: TurnChangeTarget,
        location: DiffTabLocation,
        presentation: FileOpenRequest.Presentation
    ) -> OpenDocument {
        if let existing = turnChangeDocument(for: target) {
            if presentation == .pinned {
                existing.isPreview = false
            }
            if let diff = existing.diff, case .failed = diff.content {
                diff.content = .notLoaded
            }
            select(existing)
            return existing
        }
        let document = OpenDocument(turnChange: target, location: location, isPreview: presentation == .preview)
        insert(document, presentation: presentation)
        select(document)
        return document
    }

    /// ターンの差分のタブを開いて選ぶ。指す先は `turnChangeReader` に尋ねる。分からなければ開かずに nil
    @discardableResult
    public func openTurnChange(_ target: TurnChangeTarget, presentation: FileOpenRequest.Presentation) -> OpenDocument? {
        guard let location = turnChangeReader?.turnChangeLocation(for: target) else { return nil }
        return openTurnChange(target, location: location, presentation: presentation)
    }

    /// ターンの差分を計算する（やり直す）。前の計算は止める。スナップショットは変わらないので、読み終えていれば計算しない
    func loadTurnChange(_ document: OpenDocument, force: Bool = false) {
        guard document.kind == .turnChange, let target = document.turnChange, let diff = document.diff else { return }
        guard force || diff.isNotLoaded else { return }
        let key = ObjectIdentifier(document)
        diskComparisonTasks.removeValue(forKey: key)?.cancel()
        let generation = diff.beginLoading()
        guard let reader = turnChangeReader else {
            diff.deliver(.failed(RepositoryError.notAvailable), generation: generation)
            return
        }
        let allowsLargeFile = diff.allowsLargeFile
        diskComparisonTasks[key] = Task { [weak self, weak document] in
            let result: Result<DiffTabContent, any Error>
            do {
                var input = try await reader.readTurnChange(target)
                input.allowsLargeFile = allowsLargeFile
                var content = try await TurnChangeComputer.compute(input)
                // 採否（T73）の前提。読み替えられず、テキストの変更があれば注記で未ステージの差分へ案内する。
                // 今のファイルを読めない（消えた、大きすぎる）だけなら、スナップショットの差分は出したまま採否を無効にする
                do {
                    content.editBasis = try await reader.reviewBasis(for: target, turn: input)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    Self.logger.info("Could not check the turn change for review: \(String(describing: error), privacy: .private)")
                    content.editBasis = nil
                }
                if content.editBasis == nil, case .text(let text) = content.body, !text.diff.lines.changes.isEmpty {
                    content.notes.append(.reviewUnavailable)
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
            self.diskComparisonTasks[key] = nil
            switch result {
            case .success(let content):
                diff.deliver(.loaded(content), generation: generation)
            case .failure(let error):
                Self.logger.error("Could not compute the turn change: \(String(describing: error), privacy: .private)")
                diff.deliver(.failed(error), generation: generation)
            }
        }
    }

    /// 保留したターンの差分のタブ（復元の後、まだ戻していないもの）を、両端の参照を確かめてから保存した位置に戻す。
    /// 参照がなくなっていたものと、確かめられないものは捨てる（M12）
    public func restorePendingTurnChanges() async {
        let pending = pendingTurnChanges
        guard !pending.isEmpty else { return }
        let refs = Set(pending.flatMap { [$0.target.start.refName, $0.target.end.refName] })
        let existing = await turnChangeReader?.existingSnapshots(refs)
        // 待つ間に別の呼び出しが片付けていたら何もしない
        guard pendingTurnChanges == pending else { return }
        pendingTurnChanges = []
        guard let existing else { return }
        var selection: OpenDocument?
        for tab in pending.sorted(by: { $0.index < $1.index })
        where existing.contains(tab.target.start.refName) && existing.contains(tab.target.end.refName) {
            guard turnChangeDocument(for: tab.target) == nil else { continue }
            let document = OpenDocument(turnChange: tab.target, location: tab.location, isPreview: tab.isPreview && !documents.contains(where: \.isPreview))
            insertRestored(document, at: tab.index)
            if tab.isSelected { selection = document }
        }
        if let selection {
            select(selection)
        }
    }
}
