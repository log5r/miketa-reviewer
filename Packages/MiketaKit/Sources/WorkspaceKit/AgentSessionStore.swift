import AgentKit
import Foundation
import os

// MARK: - ウィンドウの状態

/// ウィンドウの状態に保存するエージェントの領域（設計 2.5、7.2。WS-05）
public struct AgentAreaState: Codable, Sendable, Equatable {
    /// 今のセッション。なければ nil（セッションを始めていない）
    public var session: AgentSessionReference?

    public init(session: AgentSessionReference? = nil) {
        self.session = session
    }

    private enum CodingKeys: String, CodingKey {
        case session
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        session = container.decodeLeniently(AgentSessionReference?.self, forKey: .session, default: nil)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(session, forKey: .session)
    }
}

/// セッションの参照（プロバイダと ID）
public struct AgentSessionReference: Codable, Sendable, Hashable {
    public var provider: AgentProviderID
    public var id: AgentSessionID

    public init(provider: AgentProviderID, id: AgentSessionID) {
        self.provider = provider
        self.id = id
    }

    /// 記録のファイル名に使えるか。英数字と `-`、`_`、`.` だけで、`.` で始まらない（設計 6.5）
    public var isUsableAsFileName: Bool {
        let name = id.rawValue
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 200 else { return false }
        return name.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".")
        }
    }
}

// MARK: - 索引

/// `agent-sessions.json`（設計 7.1、7.2。AG-10）。アプリが始めたセッションの索引
public struct AgentSessionIndex: PersistedState {
    public static var formatVersion: Int { 1 }

    /// 作成日時の順
    public var sessions: [AgentSessionRecord]

    public init() {
        self.init(sessions: [])
    }

    public init(sessions: [AgentSessionRecord]) {
        self.sessions = sessions
    }

    /// 参照に当たる項目
    public func record(for reference: AgentSessionReference) -> AgentSessionRecord? {
        sessions.first { $0.reference == reference }
    }

    /// 参照に当たる項目を変える。なければ何もしない
    public mutating func modify(_ reference: AgentSessionReference, _ body: (inout AgentSessionRecord) -> Void) {
        guard let index = sessions.firstIndex(where: { $0.reference == reference }) else { return }
        body(&sessions[index])
    }

    private enum CodingKeys: String, CodingKey {
        case sessions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 項目ごとに読み、読めない項目と同じ参照の 2 つ目以降を捨てる
        let elements = container.decodeLeniently([Lenient<AgentSessionRecord>].self, forKey: .sessions, default: [])
        var seen = Set<AgentSessionReference>()
        sessions = elements.compactMap(\.value).filter { seen.insert($0.reference).inserted }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessions, forKey: .sessions)
    }
}

/// 索引の項目
public struct AgentSessionRecord: Codable, Sendable, Hashable {
    public var provider: AgentProviderID
    public var id: AgentSessionID
    /// 題名。最初の送信の本文から作る（設計 2.5）
    public var title: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(provider: AgentProviderID, id: AgentSessionID, title: String? = nil, createdAt: Date, updatedAt: Date) {
        self.provider = provider
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var reference: AgentSessionReference {
        AgentSessionReference(provider: provider, id: id)
    }

    /// 題名の最大の長さ
    public static let titleLimit = 80

    /// 送った本文から題名を作る。最初の文字列の内容の 1 行目の前後の空白を除き、`titleLimit` 文字までで切る。
    /// 文字列がなければ nil
    public static func title(from prompt: [PromptContent]) -> String? {
        for case .text(let text) in prompt {
            guard let line = text.split(whereSeparator: \.isNewline).lazy
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { !$0.isEmpty })
            else { continue }
            return line.count > titleLimit ? String(line.prefix(titleLimit)) + "…" : line
        }
        return nil
    }
}

/// 読めない要素を nil にして、配列の全体を捨てずに済ませるための包み
private struct Lenient<Value: Decodable>: Decodable {
    var value: Value?

    init(from decoder: any Decoder) throws {
        value = try? Value(from: decoder)
    }
}

// MARK: - 保存

/// 索引と会話の記録の読み書き（設計 6.5、7.2）。ワークスペースの状態のディレクトリを受け取る
@MainActor
public final class AgentSessionStore {
    public let directoryURL: URL
    private let indexFile: StateFile<AgentSessionIndex>
    /// 前の索引の操作。読み直しから書き込みまでを直列にする
    private var lastIndexOperation: Task<Void, Never>?
    private var recorders: [AgentSessionReference: TranscriptRecorder] = [:]

    static let logger = TranscriptFile.logger

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
        indexFile = StateFile(url: directoryURL.appending(path: "agent-sessions.json", directoryHint: .notDirectory))
    }

    public var indexURL: URL { indexFile.url }

    /// 記録のファイルの場所。ID がファイル名に使えなければ nil
    public func transcriptURL(for session: AgentSessionReference) -> URL? {
        guard session.isUsableAsFileName else { return nil }
        return directoryURL
            .appending(path: "transcripts", directoryHint: .isDirectory)
            .appending(path: "\(session.id.rawValue).jsonl", directoryHint: .notDirectory)
    }

    /// 索引を読む。前の更新が書き終わるのを待つ
    public func loadIndex() async -> AgentSessionIndex {
        let previous = lastIndexOperation
        let file = indexFile
        let operation = Task { () -> AgentSessionIndex in
            await previous?.value
            return await file.load().value
        }
        lastIndexOperation = Task { _ = await operation.value }
        return await operation.value
    }

    /// 索引を変える。前の更新が書き終わるのを待ってから読み直し、変更を当てて書く。
    /// 読み直しが失敗（権限など）なら書かない。失敗はログに残す
    public func updateIndex(_ body: @escaping @Sendable (inout AgentSessionIndex) -> Void) {
        let previous = lastIndexOperation
        let file = indexFile
        lastIndexOperation = Task {
            await previous?.value
            let loaded = await file.load()
            guard loaded.outcome != .failed else {
                Self.logger.error("Did not update the agent session index because it could not be read")
                return
            }
            var index = loaded.value
            body(&index)
            guard index != loaded.value else { return }
            do {
                try await file.save(index)
            } catch {
                Self.logger.error("Could not save the agent session index: \(String(describing: error), privacy: .private)")
            }
        }
    }

    /// 会話の記録を読む。そのセッションの記録の書き込みが終わるのを待つ
    public func loadTranscript(_ session: AgentSessionReference) async -> TranscriptLoadResult {
        guard let url = transcriptURL(for: session) else {
            return TranscriptLoadResult(records: [], outcome: .missing)
        }
        await recorders[session]?.flush()
        return await TranscriptFile(url: url, session: session).load()
    }

    /// セッションの記録の書き手。同じセッションには同じものを返す。ID がファイル名に使えなければ nil
    public func recorder(for session: AgentSessionReference) -> TranscriptRecorder? {
        if let recorder = recorders[session] { return recorder }
        guard let url = transcriptURL(for: session) else {
            Self.logger.error("Not recording a session whose ID cannot be a file name")
            return nil
        }
        let recorder = TranscriptRecorder(file: TranscriptFile(url: url, session: session))
        recorders[session] = recorder
        return recorder
    }

    /// 始めた書き込み（索引と記録）がすべて終わるまで待つ
    public func flush() async {
        await lastIndexOperation?.value
        for recorder in recorders.values {
            await recorder.flush()
        }
    }
}

/// 会話の記録の書き手（設計 6.5）。メインアクターで列に入れ、1 つの Task が順にまとめて書く
@MainActor
public final class TranscriptRecorder {
    public let file: TranscriptFile
    private var pending: [TranscriptRecord] = []
    private var drain: Task<Void, Never>?

    init(file: TranscriptFile) {
        self.file = file
    }

    /// 列に入れる。書くのはメインアクターの外
    public func append(_ record: TranscriptRecord) {
        pending.append(record)
        guard drain == nil else { return }
        drain = Task { [weak self] in
            await self?.drainPending()
        }
    }

    private func drainPending() async {
        while !pending.isEmpty {
            let batch = pending
            pending = []
            do {
                try await file.append(batch)
            } catch {
                // 失敗はログに残して続ける（設計 6.5）
                TranscriptFile.logger.error("Could not record \(batch.count, privacy: .public) transcript lines")
            }
        }
        drain = nil
    }

    /// 列に入れたものを書き終えるまで待つ
    public func flush() async {
        while let drain {
            await drain.value
        }
    }
}
