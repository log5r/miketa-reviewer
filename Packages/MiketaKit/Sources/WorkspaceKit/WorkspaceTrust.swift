import Foundation

/// 記録する信頼の判定（仕様 WS-07、設計書 7.3）
public enum TrustDecision: String, Codable, Sendable, Hashable {
    /// 信頼する
    case trusted
    /// 制限モードで開く
    case restricted
}

/// ワークスペースの信頼の状態（設計書 2.5、7.3）。
///
/// `.trusted` 以外はすべて制限モードとして扱う。git の実行（状態の取得を含む）とエージェントのセッションの開始は、
/// `.trusted` のときだけ行う（仕様 WS-07、NFR-11）。
public enum WorkspaceTrust: Sendable, Hashable {
    /// 未確認。記録がない、記録が読めない、まだ読んでいない
    case undetermined
    /// 制限モードを選んだ
    case restricted
    /// 信頼済み
    case trusted

    /// 記録の判定から状態を作る。nil（記録がない、読めない）は `.undetermined`
    public init(_ decision: TrustDecision?) {
        switch decision {
        case .trusted: self = .trusted
        case .restricted: self = .restricted
        case nil: self = .undetermined
        }
    }
}

/// `trust.json`（設計書 7.1、7.3）。正規化パスごとの判定
public struct TrustRecords: PersistedState {
    public static var formatVersion: Int { 1 }

    /// キーは正規化パス（`WorkspaceID.normalizedPath`）
    public var workspaces: [String: TrustRecord]

    public init() {
        self.init(workspaces: [:])
    }

    public init(workspaces: [String: TrustRecord]) {
        self.workspaces = workspaces
    }

    private enum CodingKeys: String, CodingKey {
        case workspaces
    }

    /// 項目単位で読めないもの（判定が欠けている、知らない値）は読み飛ばす。その項目だけが未確認になる
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var workspaces: [String: TrustRecord] = [:]
        if let entries = try? container.nestedContainer(keyedBy: PathKey.self, forKey: .workspaces) {
            for key in entries.allKeys {
                if let record = try? entries.decode(TrustRecord.self, forKey: key) {
                    workspaces[key.stringValue] = record
                }
            }
        }
        self.workspaces = workspaces
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(workspaces, forKey: .workspaces)
    }

    /// 正規化パスをそのままキーにする
    private struct PathKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// 1 つのフォルダの判定
public struct TrustRecord: Codable, Sendable, Equatable {
    public var decision: TrustDecision
    /// 判定を記録した日時
    public var decidedAt: Date?

    public init(decision: TrustDecision, decidedAt: Date? = nil) {
        self.decision = decision
        self.decidedAt = decidedAt
    }

    private enum CodingKeys: String, CodingKey {
        case decision, decidedAt
    }

    /// 判定は欠けていたり知らない値だったりすれば読めない（項目ごと読み飛ばされる）。日時は読めなければ nil
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decision = try container.decode(TrustDecision.self, forKey: .decision)
        decidedAt = container.decodeLeniently(Date?.self, forKey: .decidedAt, default: nil)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(decision, forKey: .decision)
        try container.encodeIfPresent(decidedAt, forKey: .decidedAt)
    }
}

/// 信頼の記録（`trust.json`）の読み書き（設計書 7.3）。アプリで 1 つ作り、すべてのウィンドウで共有する。
///
/// - 照合は正規化パス（`WorkspaceID.normalizedPath`）の一致で行う
/// - 記録が読めないとき（ない、壊れている、未来の版、権限などで読めない）は nil（未確認）を返す。信頼済みにはしない
/// - 読み込みと記録は、前の操作の完了を待ってから始める。記録はファイルを読み直して 1 項目だけを書き換えるので、
///   複数のウィンドウから同時に記録しても項目を失わない
@MainActor
public final class WorkspaceTrustStore {
    /// `trust.json` の場所
    public let fileURL: URL

    private let file: StateFile<TrustRecords>
    private let now: @Sendable () -> Date
    /// 最後に始めた操作。次の操作はこれの完了を待つ
    private var lastOperation: Task<Void, Never>?

    public convenience init(storage: StateStorage) {
        self.init(storage: storage, now: { Date() })
    }

    /// - Parameter now: 記録する日時。テストでは固定の値を返す
    public init(storage: StateStorage, now: @escaping @Sendable () -> Date) {
        fileURL = storage.trustFileURL
        file = StateFile(url: storage.trustFileURL)
        self.now = now
    }

    /// `id` のフォルダの判定。記録がないか、記録が読めなければ nil（未確認）
    public func decision(for id: WorkspaceID) async -> TrustDecision? {
        let file = file
        let previous = lastOperation
        let operation = Task { () -> StateFileLoadResult<TrustRecords> in
            await previous?.value
            return await file.load()
        }
        lastOperation = Task { _ = await operation.value }
        let result = await operation.value
        guard result.outcome == .loaded else {
            if result.outcome != .missing {
                stateLogger.notice("Trust records are unreadable; treating the workspace as undetermined")
            }
            return nil
        }
        return result.value.workspaces[id.normalizedPath]?.decision
    }

    /// `id` のフォルダの判定を記録する。ファイルを読み直し、その項目だけを書き換えて書く。
    ///
    /// - Throws: `WorkspaceError.stateFileFailed`。書けなかったか、既存のファイルが読めなかった（上書きで消さないよう書かない）
    public func record(_ decision: TrustDecision, for id: WorkspaceID) async throws {
        let file = file
        let record = TrustRecord(decision: decision, decidedAt: now())
        let previous = lastOperation
        let operation = Task { () throws -> Void in
            await previous?.value
            let current = await file.load()
            if current.outcome == .failed {
                throw WorkspaceError.stateFileFailed(errno: EIO)
            }
            var records = current.value
            records.workspaces[id.normalizedPath] = record
            try await file.save(records)
        }
        lastOperation = Task { _ = await operation.result }
        do {
            try await operation.value
        } catch {
            stateLogger.error("Could not record workspace trust: \(String(describing: error), privacy: .private)")
            throw error
        }
    }

    /// `id` のフォルダの記録を消す（信頼の取り消し。設計 2.2）。ファイルを読み直し、その項目だけを消して書く。
    /// 記録がなければ書かない。
    ///
    /// - Throws: `WorkspaceError.stateFileFailed`。書けなかったか、既存のファイルが読めなかった
    public func removeDecision(for id: WorkspaceID) async throws {
        let file = file
        let previous = lastOperation
        let operation = Task { () throws -> Void in
            await previous?.value
            let current = await file.load()
            switch current.outcome {
            case .missing:
                return
            case .failed:
                throw WorkspaceError.stateFileFailed(errno: EIO)
            default:
                break
            }
            var records = current.value
            guard records.workspaces.removeValue(forKey: id.normalizedPath) != nil else { return }
            try await file.save(records)
        }
        lastOperation = Task { _ = await operation.result }
        do {
            try await operation.value
        } catch {
            stateLogger.error("Could not remove workspace trust: \(String(describing: error), privacy: .private)")
            throw error
        }
    }
}

/// 1 つのワークスペースの信頼の記録の読み書き先（設計書 7.3）。`WorkspaceSession` に渡す
public struct WorkspaceTrustBinding: Sendable {
    public let store: WorkspaceTrustStore
    /// 照合に使う識別子（正規化パス）
    public let workspaceID: WorkspaceID

    public init(store: WorkspaceTrustStore, workspaceID: WorkspaceID) {
        self.store = store
        self.workspaceID = workspaceID
    }
}
