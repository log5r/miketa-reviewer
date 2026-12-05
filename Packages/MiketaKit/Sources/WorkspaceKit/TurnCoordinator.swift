import AgentKit
import Foundation
import GitKit
import os

// MARK: - 協力するもの

/// 送信の前に文書を保存する役（設計 6.4）。`OpenDocuments` が実装し、テストでは偽物を使う
@MainActor
public protocol TurnDocumentSaving: AnyObject {
    /// 未保存の変更がある文書のパス（タブの並び順）
    var unsavedDocumentPaths: [WorkspacePath] { get }
    /// 未保存の文書をすべて保存し、保存できなかったものを返す
    func saveBeforeAgentMessage() async -> [TurnSaveFailure]
}

/// 送信の前に保存できなかった文書
public struct TurnSaveFailure: Sendable, Equatable {
    public var path: WorkspacePath
    public var result: DocumentSaveResult

    public init(path: WorkspacePath, result: DocumentSaveResult) {
        self.path = path
        self.result = result
    }
}

/// 送信の前の保存を切っているときに、未保存の文書があったときの選択（計画 3 の M7）
public enum UnsavedDocumentsChoice: Sendable, Hashable {
    case saveAndSend
    case sendWithoutSaving
    case cancel
}

/// ターンの終わりと権限要求の通知（AG-11）。出すかどうか（アプリが前面か）は実装が決める（T74）
@MainActor
public protocol TurnNotifying: AnyObject {
    func turnDidEnd(_ summary: TurnSummary)
    func permissionRequested(_ request: PermissionRequest)
}

/// `TurnCoordinator` が使うもの
public struct TurnEnvironment {
    /// ワークスペースが信頼済みか（WS-07）
    public var isTrusted: @MainActor () -> Bool
    /// スナップショット。送るときと終わるときに読む。Git リポジトリでなければ nil（記録しない）
    public var snapshots: @MainActor () -> (any SnapshotStore)?
    public var documents: any TurnDocumentSaving
    /// 送信の前に保存するか（設定。M7）
    public var savesBeforeAgentMessage: @MainActor () -> Bool
    /// 保存を切っていて未保存の文書があるときに、どうするかを尋ねる
    public var askAboutUnsavedDocuments: @MainActor ([WorkspacePath]) async -> UnsavedDocumentsChoice
    public var notifier: any TurnNotifying

    public init(
        isTrusted: @escaping @MainActor () -> Bool,
        snapshots: @escaping @MainActor () -> (any SnapshotStore)?,
        documents: any TurnDocumentSaving,
        savesBeforeAgentMessage: @escaping @MainActor () -> Bool,
        askAboutUnsavedDocuments: @escaping @MainActor ([WorkspacePath]) async -> UnsavedDocumentsChoice,
        notifier: any TurnNotifying
    ) {
        self.isTrusted = isTrusted
        self.snapshots = snapshots
        self.documents = documents
        self.savesBeforeAgentMessage = savesBeforeAgentMessage
        self.askAboutUnsavedDocuments = askAboutUnsavedDocuments
        self.notifier = notifier
    }
}

// MARK: - 要約と失敗

/// ターンの要約（AG-13。設計 6.4）
public struct TurnSummary: Sendable, Hashable {
    public var turn: TurnID
    public var stopReason: StopReason
    /// 開始時と終了時の記録。記録しなかった、できなかったときは nil
    public var start: Snapshot?
    public var end: Snapshot?
    public var comparison: Comparison
    /// ターンの間に HEAD が変わった（開始時と終了時の記録の HEAD が違う）。注意を出す
    public var headChanged: Bool
    /// 終了時の記録から除いた未追跡ファイル
    public var excluded: [SnapshotExclusion]

    public enum Comparison: Sendable, Hashable {
        /// 開始時と終了時を比べた（変更がなければ空）
        case compared([TreeChange])
        /// Git リポジトリでない
        case notRepository
        /// 開始時に記録しなかった（スナップショットなしで送った）
        case notRecorded
        /// 終了時の記録か比較に失敗した
        case failed(String)
    }

    /// 変更されたファイル（比べられなかったときは空）
    public var changes: [TreeChange] {
        if case .compared(let changes) = comparison { changes } else { [] }
    }

    public init(
        turn: TurnID,
        stopReason: StopReason,
        start: Snapshot?,
        end: Snapshot?,
        comparison: Comparison,
        headChanged: Bool,
        excluded: [SnapshotExclusion]
    ) {
        self.turn = turn
        self.stopReason = stopReason
        self.start = start
        self.end = end
        self.comparison = comparison
        self.headChanged = headChanged
        self.excluded = excluded
    }
}

/// 送信の失敗（設計 6.4）
public enum TurnSendError: Error {
    /// 信頼されていないワークスペース（WS-07）
    case untrusted
    /// ターン中は送れない（M6）
    case turnInProgress
    /// 未保存の文書の確認で「キャンセル」が選ばれた
    case cancelled
    /// 保存できなかった文書がある。送っていない
    case saveFailed([TurnSaveFailure])
    /// 開始時の記録に失敗した。送っていない。利用者が選べば `withoutSnapshot` で送り直す
    case snapshotFailed(any Error)
    /// エージェントが受け付けなかった
    case promptFailed(any Error)
}

// MARK: - TurnCoordinator

/// 送信からターンの終わりまで（信頼、保存、スナップショット、送信、終了時の比較と要約、通知）をまとめる（設計 6.4。
/// AG-11、AG-13、RV-01、ED-08、WS-07）。出来事の列は呼び出し側が読み、`handle(_:)` に渡す
@MainActor
@Observable
public final class TurnCoordinator {
    /// 進行中のターン
    public private(set) var currentTurn: TurnID?
    /// 最後に終わったターンの要約
    public private(set) var lastSummary: TurnSummary?

    @ObservationIgnored private let session: any AgentSession
    @ObservationIgnored private let environment: TurnEnvironment
    @ObservationIgnored private var turnStart: Snapshot?
    @ObservationIgnored private var isSending = false
    /// 送信の途中（`prompt` が戻る前）に届いたターンの終わり。戻った後に処理する
    @ObservationIgnored private var earlyEnds: [TurnID: StopReason] = [:]
    /// 送信の途中（`prompt` が戻る前）に CLI が終わったときの、ターンの終わり方。戻った後に処理する
    @ObservationIgnored private var earlyTermination: StopReason?
    /// 終了時の記録と比較をしているターン。終わるまで `currentTurn` を残し、次の送信と重ねて終わらせるのを防ぐ
    @ObservationIgnored private var finishingTurn: TurnID?

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit", category: "WorkspaceKit.turn")

    public init(session: any AgentSession, environment: TurnEnvironment) {
        self.session = session
        self.environment = environment
    }

    private var scope: SnapshotScope {
        .session(session.id.rawValue)
    }

    /// 送る。手順は 信頼 → ターン中でないか → 保存 → turn-start → prompt（設計 6.4）。
    ///
    /// - Parameter withoutSnapshot: 開始時の記録をしない（記録に失敗した後に、利用者が選んだとき）
    @discardableResult
    public func send(_ content: [PromptContent], withoutSnapshot: Bool = false) async throws(TurnSendError) -> TurnID {
        guard environment.isTrusted() else { throw .untrusted }
        guard currentTurn == nil, !isSending else { throw .turnInProgress }
        isSending = true
        defer {
            isSending = false
            earlyEnds.removeAll()
            earlyTermination = nil
        }

        try await saveDocuments()

        var start: Snapshot?
        if !withoutSnapshot, let snapshots = environment.snapshots() {
            do {
                start = try await snapshots.record(.turnStart, scope: scope)
            } catch {
                Self.logger.error("Recording the turn start failed: \(String(describing: error), privacy: .private)")
                throw .snapshotFailed(error)
            }
        }

        let turn: TurnID
        do {
            turn = try await session.prompt(content)
        } catch {
            throw .promptFailed(error)
        }
        currentTurn = turn
        turnStart = start
        // prompt が戻る前に終わりか CLI の終了が届いていたら、ここで処理する。ターンの終わりを優先する
        if let reason = earlyEnds.removeValue(forKey: turn) ?? earlyTermination {
            await finishTurn(turn, reason: reason)
        }
        return turn
    }

    /// 保存（ED-08、M7）。設定がオンなら保存し、オフで未保存があれば尋ねる。保存できなければ送らない
    private func saveDocuments() async throws(TurnSendError) {
        let documents = environment.documents
        if !environment.savesBeforeAgentMessage() {
            let unsaved = documents.unsavedDocumentPaths
            guard !unsaved.isEmpty else { return }
            switch await environment.askAboutUnsavedDocuments(unsaved) {
            case .saveAndSend: break
            case .sendWithoutSaving: return
            case .cancel: throw .cancelled
            }
        }
        let failures = await documents.saveBeforeAgentMessage()
        if !failures.isEmpty {
            throw .saveFailed(failures)
        }
    }

    /// セッションの出来事を受け取る。ターンの終わりで記録と比較をし、要約を作って通知する。権限要求を通知する
    public func handle(_ event: AgentEvent) async {
        switch event.kind {
        case .turnEnded(let turn, let reason):
            if turn == currentTurn {
                await finishTurn(turn, reason: reason)
            } else if isSending {
                earlyEnds[turn] = reason
            }
        case .terminated(let termination):
            let reason: StopReason = termination.reason == .closed ? .cancelled : .error(message: termination.diagnostics)
            if let turn = currentTurn {
                await finishTurn(turn, reason: reason)
            } else if isSending {
                earlyTermination = reason
            }
        case .permissionRequest(let request):
            environment.notifier.permissionRequested(request)
        default:
            break
        }
    }

    /// 終了時の記録と比較をして、要約を通知する。終わるまで `currentTurn` を残すので、その間は送れない。
    /// その間に届いた同じターンの終わりと CLI の終了は無視する
    private func finishTurn(_ turn: TurnID, reason: StopReason) async {
        guard finishingTurn == nil else { return }
        finishingTurn = turn
        let start = turnStart

        var end: Snapshot?
        let comparison: TurnSummary.Comparison
        if let snapshots = environment.snapshots() {
            if let start {
                do {
                    end = try await snapshots.record(.turnEnd, scope: scope)
                    comparison = .compared(try await snapshots.changes(from: start, to: end!))
                } catch {
                    Self.logger.error("Recording or comparing the turn end failed: \(String(describing: error), privacy: .private)")
                    comparison = .failed(String(describing: error))
                }
            } else {
                comparison = .notRecorded
            }
        } else {
            comparison = .notRepository
        }
        let summary = TurnSummary(
            turn: turn,
            stopReason: reason,
            start: start,
            end: end,
            comparison: comparison,
            headChanged: start != nil && end != nil && start?.head != end?.head,
            excluded: end?.excluded ?? []
        )
        currentTurn = nil
        turnStart = nil
        finishingTurn = nil
        lastSummary = summary
        environment.notifier.turnDidEnd(summary)
    }
}

// MARK: - OpenDocuments

extension OpenDocuments: TurnDocumentSaving {
    public var unsavedDocumentPaths: [WorkspacePath] {
        documentsWithUnsavedChanges.map(\.path)
    }

    /// 自動保存と同じ入口で、衝突とディスク上にない文書も含めて保存する。待つ間に閉じたタブ（`.cancelled`）は数えない
    public func saveBeforeAgentMessage() async -> [TurnSaveFailure] {
        let policy = AutosavePolicy(savesWhenInactive: false, savesBeforeAgentMessage: true)
        return await autosave(on: .beforeAgentMessage, policy: policy).compactMap { outcome in
            switch outcome.result {
            case .saved, .cancelled: nil
            default: TurnSaveFailure(path: outcome.document.path, result: outcome.result)
            }
        }
    }
}
