import AgentKit
import Foundation
import GitKit
import os

// MARK: - 記録の中身

/// 会話の記録の 1 行の中身（設計 6.5）。出来事（設計 6.2）のうち表示に使うものと、アプリの側の出来事
public enum TranscriptEntry: Sendable, Hashable, Codable {
    /// ターンが始まった。送った本文と組にする
    case turnStarted(TurnID, prompt: [PromptContent])
    case messageChunk(ContentChunk)
    case thoughtChunk(ContentChunk)
    case toolCall(ToolCall)
    case toolCallUpdate(ToolCallUpdate)
    case plan(AgentPlan)
    case permissionRequest(PermissionRequest)
    case permissionRequestResolved(PermissionRequestID)
    /// アプリが権限要求に応えた
    case permissionDecision(PermissionRequestID, PermissionDecision)
    case turnEnded(TurnID, StopReason)
    /// ターンの要約（設計 6.4）
    case turnSummary(TurnSummaryRecord)
    case terminated(AgentTermination)
    /// 未知の出来事。`raw` だけを残す
    case unknown
    /// 表示に使わない出来事（使用量、能力の変化）。`raw` を残すためだけに書く
    case other

    /// 出来事から作る。表示に使わない出来事（使用量、能力の変化）は `other`。
    /// 送った本文が要る `turnStarted` は nil（呼び出し側が本文と組にする）
    public init?(_ kind: AgentEvent.Kind) {
        switch kind {
        case .turnStarted:
            return nil
        case .usage, .capabilitiesChanged:
            self = .other
        case .messageChunk(let chunk): self = .messageChunk(chunk)
        case .thoughtChunk(let chunk): self = .thoughtChunk(chunk)
        case .toolCall(let call): self = .toolCall(call)
        case .toolCallUpdate(let update): self = .toolCallUpdate(update)
        case .plan(let plan): self = .plan(plan)
        case .permissionRequest(let request): self = .permissionRequest(request)
        case .permissionRequestResolved(let id): self = .permissionRequestResolved(id)
        case .turnEnded(let turn, let reason): self = .turnEnded(turn, reason)
        case .unknown: self = .unknown
        case .terminated(let termination): self = .terminated(termination)
        }
    }
}

/// 記録の 1 行（設計 6.5）
public struct TranscriptRecord: Sendable, Hashable {
    public var date: Date
    public var entry: TranscriptEntry
    /// 受け取った行。出来事が持つときだけ
    public var raw: RawMessage?

    public init(date: Date, entry: TranscriptEntry, raw: RawMessage? = nil) {
        self.date = date
        self.entry = entry
        self.raw = raw
    }
}

extension TranscriptRecord: Codable {
    private enum CodingKeys: String, CodingKey {
        case date, entry, raw
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(Date.self, forKey: .date)
        entry = try container.decode(TranscriptEntry.self, forKey: .entry)
        // raw は JSON の値として埋め込む。読めなかった行は文字列で書いてある
        switch try container.decodeIfPresent(JSONValue.self, forKey: .raw) {
        case nil:
            raw = nil
        case .string(let text)?:
            raw = RawMessage(Data(text.utf8))
        case let value?:
            raw = (try? JSONEncoder().encode(value)).map(RawMessage.init)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(date, forKey: .date)
        try container.encode(entry, forKey: .entry)
        if let raw {
            try container.encode(raw.json ?? .string(String(decoding: raw.data, as: UTF8.self)), forKey: .raw)
        }
    }
}

/// ターンの要約の保存する形（設計 6.4、6.5）。差分を開くのに使う参照と、変更されたファイルを持つ
public struct TurnSummaryRecord: Sendable, Hashable, Codable {
    public var turn: TurnID
    public var stopReason: StopReason
    public var start: SnapshotReference?
    public var end: SnapshotReference?
    public var comparison: Comparison
    public var headChanged: Bool
    /// 終了時の記録から除いた未追跡ファイル（リポジトリのルートからのパス）
    public var excluded: [String]

    public struct SnapshotReference: Sendable, Hashable, Codable {
        public var refName: String
        public var commit: String

        public init(refName: String, commit: String) {
            self.refName = refName
            self.commit = commit
        }
    }

    public enum Comparison: Sendable, Hashable, Codable {
        case compared([ChangedFile])
        case notRepository
        case notRecorded
        case failed(String)
    }

    /// 変更されたファイル
    public struct ChangedFile: Sendable, Hashable, Codable {
        public enum Kind: String, Sendable, Hashable, Codable {
            case added, modified, deleted, renamed, copied, typeChanged
        }

        public var kind: Kind
        /// 変更の後のパス（削除では前のパス）
        public var path: String
        /// 名前変更とコピーの元のパス
        public var oldPath: String?

        public init(kind: Kind, path: String, oldPath: String? = nil) {
            self.kind = kind
            self.path = path
            self.oldPath = oldPath
        }

        public init(_ change: TreeChange) {
            switch change.kind {
            case .added: self.init(kind: .added, path: change.newPath.string)
            case .deleted: self.init(kind: .deleted, path: change.oldPath.string)
            case .renamed: self.init(kind: .renamed, path: change.newPath.string, oldPath: change.oldPath.string)
            case .copied: self.init(kind: .copied, path: change.newPath.string, oldPath: change.oldPath.string)
            case .typeChanged: self.init(kind: .typeChanged, path: change.newPath.string)
            case .modified, .unmerged: self.init(kind: .modified, path: change.newPath.string)
            }
        }
    }

    public init(
        turn: TurnID,
        stopReason: StopReason,
        start: SnapshotReference?,
        end: SnapshotReference?,
        comparison: Comparison,
        headChanged: Bool,
        excluded: [String]
    ) {
        self.turn = turn
        self.stopReason = stopReason
        self.start = start
        self.end = end
        self.comparison = comparison
        self.headChanged = headChanged
        self.excluded = excluded
    }

    public init(_ summary: TurnSummary) {
        let comparison: Comparison = switch summary.comparison {
        case .compared(let changes): .compared(changes.map(ChangedFile.init))
        case .notRepository: .notRepository
        case .notRecorded: .notRecorded
        case .failed(let message): .failed(message)
        }
        self.init(
            turn: summary.turn,
            stopReason: summary.stopReason,
            start: summary.start.map { SnapshotReference(refName: $0.refName, commit: $0.commit.hex) },
            end: summary.end.map { SnapshotReference(refName: $0.refName, commit: $0.commit.hex) },
            comparison: comparison,
            headChanged: summary.headChanged,
            excluded: summary.excluded.map(\.path.string)
        )
    }
}

// MARK: - ファイル

/// 会話の記録の読み込みの結果
public struct TranscriptLoadResult: Sendable {
    public enum Outcome: Sendable, Equatable {
        case loaded
        case missing
        /// 見出しが読めない、未来の版のファイルを、この名前に退避した
        case quarantined(URL)
        /// 読めなかった（権限など）。ファイルには触れていない
        case failed
    }

    public var records: [TranscriptRecord]
    public var outcome: Outcome
    /// 読めずに飛ばした行の数
    public var skippedLines: Int

    public init(records: [TranscriptRecord], outcome: Outcome, skippedLines: Int = 0) {
        self.records = records
        self.outcome = outcome
        self.skippedLines = skippedLines
    }
}

/// `transcripts/<session-id>.jsonl`（設計 6.5、7.1）。1 行目が見出しの JSON Lines
public struct TranscriptFile: Sendable {
    public static let formatVersion = 1
    static let quarantineLimit = 3
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.agent")

    public let url: URL
    public let session: AgentSessionReference

    public init(url: URL, session: AgentSessionReference) {
        self.url = url
        self.session = session
    }

    /// 見出しの行
    struct Header: Codable, Equatable {
        var formatVersion: Int
        var provider: AgentProviderID
        var sessionID: AgentSessionID
    }

    private struct VersionProbe: Decodable {
        var formatVersion: Int
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601) { return date }
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an ISO 8601 date"))
        }
        return decoder
    }

    /// 1 行の JSON（改行を含まない）
    static func encodeLine(_ record: TranscriptRecord) throws -> Data {
        try makeEncoder().encode(record)
    }

    /// 読む。投げずに、読めなければ空と理由を返す。見出しが読めない、未来の版のファイルは退避する
    @concurrent
    public func load() async -> TranscriptLoadResult {
        loadSynchronously(now: Date())
    }

    func loadSynchronously(now: Date) -> TranscriptLoadResult {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            return TranscriptLoadResult(records: [], outcome: .missing)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            Self.logger.error("Could not read transcript \(path, privacy: .private): \(String(describing: error), privacy: .private)")
            return TranscriptLoadResult(records: [], outcome: .failed)
        }
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)[...]
        let decoder = Self.makeDecoder()
        guard let first = lines.popFirst(),
              let probe = try? decoder.decode(VersionProbe.self, from: Data(first)),
              probe.formatVersion >= 1, probe.formatVersion <= Self.formatVersion
        else {
            Self.logger.error("Unreadable transcript header: \(path, privacy: .private)")
            guard let movedTo = UnreadableFileQuarantine.moveAside(url, now: now, keeping: Self.quarantineLimit, logger: Self.logger) else {
                return TranscriptLoadResult(records: [], outcome: .failed)
            }
            return TranscriptLoadResult(records: [], outcome: .quarantined(movedTo))
        }
        var records: [TranscriptRecord] = []
        var skipped = 0
        for line in lines {
            if let record = try? decoder.decode(TranscriptRecord.self, from: Data(line)) {
                records.append(record)
            } else {
                skipped += 1
            }
        }
        if skipped > 0 {
            Self.logger.notice("Skipped \(skipped, privacy: .public) unreadable transcript lines")
        }
        return TranscriptLoadResult(records: records, outcome: .loaded, skippedLines: skipped)
    }

    /// 追記する。ファイルがなければ見出しを書いてから。ディレクトリはなければ作る。
    ///
    /// - Throws: `WorkspaceError.stateFileFailed`
    @concurrent
    public func append(_ records: [TranscriptRecord]) async throws {
        try appendSynchronously(records)
    }

    func appendSynchronously(_ records: [TranscriptRecord]) throws {
        guard !records.isEmpty else { return }
        var data = Data()
        let encoder = Self.makeEncoder()
        let path = url.path(percentEncoded: false)
        let exists = FileManager.default.fileExists(atPath: path)
        do {
            if !exists {
                data.append(try encoder.encode(Header(formatVersion: Self.formatVersion, provider: session.provider, sessionID: session.id)))
                data.append(UInt8(ascii: "\n"))
            }
            for record in records {
                data.append(try encoder.encode(record))
                data.append(UInt8(ascii: "\n"))
            }
        } catch {
            Self.logger.fault("Could not encode transcript: \(String(describing: error), privacy: .private)")
            throw WorkspaceError.stateFileFailed(errno: EINVAL)
        }
        do {
            if !exists {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            let descriptor = open(path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(descriptor) }
            // 異常終了で途中まで書いた行があれば、その行を閉じてから書く（新しい行をつなげて壊さない）
            var size = stat()
            if exists, fstat(descriptor, &size) == 0, size.st_size > 0 {
                var last: UInt8 = 0
                if pread(descriptor, &last, 1, size.st_size - 1) == 1, last != UInt8(ascii: "\n") {
                    data.insert(UInt8(ascii: "\n"), at: data.startIndex)
                }
            }
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    offset += written
                }
            }
        } catch let error as POSIXError {
            Self.logger.error("Could not append to transcript \(path, privacy: .private): \(String(describing: error), privacy: .private)")
            throw WorkspaceError.stateFileFailed(errno: error.code.rawValue)
        } catch {
            Self.logger.error("Could not append to transcript \(path, privacy: .private): \(String(describing: error), privacy: .private)")
            throw WorkspaceError.stateFileFailed(errno: EIO)
        }
    }
}
