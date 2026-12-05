import Foundation
import os

/// 版つきの JSON ファイルに保存する値（設計書 7.2）。
///
/// キー付きの形で符号化し、`formatVersion` という項目を自分では持たない（`StateFile` が同じ階層に書き足す）。
/// 項目を足すときは版を上げず、`init(from:)` で項目の欠落と読めない値を既定値にする（`decodeLeniently`）。
/// 版を上げるのは、既存の項目の名前、型、意味を変えるときだけにする。
public protocol PersistedState: Codable, Sendable, Equatable {
    /// 現在の版
    static var formatVersion: Int { get }
    /// ファイルがないとき、退避したときの値
    init()
}

extension CodingUserInfoKey {
    /// 読んでいるファイルの版。`PersistedState` の `init(from:)` が古い版から移行するときに使う
    public static let persistedStateFormatVersion = CodingUserInfoKey(rawValue: "MiketaPersistedStateFormatVersion")!
}

extension KeyedDecodingContainer {
    /// 項目がないか、項目の値が読めなければ `defaultValue` を返す（設計書 7.2 の形式の発展）
    public func decodeLeniently<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: T) -> T {
        guard let value = try? decodeIfPresent(type, forKey: key) else { return defaultValue }
        return value
    }
}

/// `StateFile.load()` の結果
public struct StateFileLoadResult<Value: PersistedState>: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// 読めた
        case loaded
        /// ファイルがない
        case missing
        /// 未来の版か壊れたファイルを、この名前に退避した
        case quarantined(URL)
        /// 読めなかった（権限など）。ファイルには触れていない
        case failed
    }

    /// 読んだ値。読めなければ `Value()`
    public var value: Value
    public var outcome: Outcome

    public init(value: Value, outcome: Outcome) {
        self.value = value
        self.outcome = outcome
    }
}

/// 1 つの JSON ファイルの読み書き（設計書 7.2）。
///
/// 読み書きは `@concurrent` でメインアクターの外で動く。同じファイルへの書き込みの順序は呼び出し側が守る
/// （`WorkspaceStateKeeper` は前の書き込みを待ってから次を始める）。
public struct StateFile<Value: PersistedState>: Sendable {
    public let url: URL

    /// 退避したファイルを、名前ごとにいくつ残すか
    static var quarantineLimit: Int { 3 }

    public init(url: URL) {
        self.url = url
    }

    /// 読む。投げずに、読めなければ既定値と理由を返す。未来の版と壊れたファイルは退避する。
    @concurrent
    public func load() async -> StateFileLoadResult<Value> {
        loadSynchronously(now: Date())
    }

    /// アトミックに書く。失敗しても元のファイルは残る。
    ///
    /// - Throws: `WorkspaceError.stateFileFailed`
    @concurrent
    public func save(_ value: Value) async throws {
        try saveSynchronously(value)
    }

    // MARK: - 読み込み

    func loadSynchronously(now: Date) -> StateFileLoadResult<Value> {
        removeLeftoverTemporaryFiles()
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            return StateFileLoadResult(value: Value(), outcome: .missing)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            Self.logger.error("Could not read state file \(path, privacy: .private): \(String(describing: error), privacy: .private)")
            return StateFileLoadResult(value: Value(), outcome: .failed)
        }
        switch Self.decode(data) {
        case .success(let value):
            return StateFileLoadResult(value: value, outcome: .loaded)
        case .failure(let failure):
            Self.logger.error("Unreadable state file \(path, privacy: .private): \(String(describing: failure), privacy: .public)")
            guard let movedTo = quarantine(now: now) else {
                return StateFileLoadResult(value: Value(), outcome: .failed)
            }
            return StateFileLoadResult(value: Value(), outcome: .quarantined(movedTo))
        }
    }

    /// 読めない理由
    enum DecodeFailure: Error, Equatable {
        /// JSON として読めない、`formatVersion` がない、`Value` として読めない
        case malformed
        /// 未来の版
        case futureVersion(Int)
    }

    private struct VersionProbe: Decodable {
        var formatVersion: Int
    }

    static func decode(_ data: Data) -> Result<Value, DecodeFailure> {
        let decoder = makeDecoder()
        guard let probe = try? decoder.decode(VersionProbe.self, from: data), probe.formatVersion >= 1 else {
            return .failure(.malformed)
        }
        guard probe.formatVersion <= Value.formatVersion else {
            return .failure(.futureVersion(probe.formatVersion))
        }
        decoder.userInfo[.persistedStateFormatVersion] = probe.formatVersion
        guard let value = try? decoder.decode(Value.self, from: data) else {
            return .failure(.malformed)
        }
        return .success(value)
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - 書き込み

    /// `Value` に `formatVersion` を書き足す包み
    private struct Envelope: Encodable {
        var value: Value

        enum CodingKeys: String, CodingKey {
            case formatVersion
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(Value.formatVersion, forKey: .formatVersion)
            try value.encode(to: encoder)
        }
    }

    static func encode(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Envelope(value: value))
    }

    /// - Parameter afterWritingTemporaryFile: テスト用。一時ファイルを書き終えて置き換える前に呼ぶ。投げると書き込みは失敗する
    func saveSynchronously(_ value: Value, afterWritingTemporaryFile: ((URL) throws -> Void)? = nil) throws {
        let data: Data
        do {
            data = try Self.encode(value)
        } catch {
            Self.logger.fault("Could not encode state: \(String(describing: error), privacy: .private)")
            throw WorkspaceError.stateFileFailed(errno: EINVAL)
        }
        try AtomicFileWriter.write(data, to: url, afterWritingTemporaryFile: afterWritingTemporaryFile)
    }

    // MARK: - 退避と片付け

    /// ファイルを `<名前>.unreadable-<UTC の日時>.json` に移し、古い退避を消す。移せなければ nil
    func quarantine(now: Date) -> URL? {
        UnreadableFileQuarantine.moveAside(url, now: now, keeping: Self.quarantineLimit, logger: Self.logger)
    }

    /// 異常終了で残った自分の一時ファイル（`.<名前>.<UUID>.tmp`）を消す
    private func removeLeftoverTemporaryFiles() {
        let directory = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent)."
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) else {
            return
        }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(AtomicFileWriter.temporarySuffix) {
            try? FileManager.default.removeItem(at: directory.appending(path: name, directoryHint: .notDirectory))
        }
    }

    /// `yyyyMMdd'T'HHmmss'Z'`（UTC）
    static func timestamp(_ date: Date) -> String {
        UnreadableFileQuarantine.timestamp(date)
    }

    static var logger: Logger { stateLogger }
}

/// 読めないファイルの退避（設計書 7.2、6.5）。状態のファイルと会話の記録が使う
enum UnreadableFileQuarantine {
    /// ファイルを `<名前>.unreadable-<UTC の日時>.<拡張子>` に移し、名前ごとに新しい `limit` 個を残して古い退避を消す。
    /// 移せなければ nil
    static func moveAside(_ url: URL, now: Date, keeping limit: Int, logger: Logger) -> URL? {
        let directory = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let pathExtension = url.pathExtension
        let prefix = "\(base).unreadable-"
        let stamp = timestamp(now)
        var destination = directory.appending(path: "\(prefix)\(stamp).\(pathExtension)", directoryHint: .notDirectory)
        var number = 2
        while FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
            destination = directory.appending(path: "\(prefix)\(stamp)-\(number).\(pathExtension)", directoryHint: .notDirectory)
            number += 1
        }
        do {
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            logger.error("Could not move aside unreadable file: \(String(describing: error), privacy: .private)")
            return nil
        }
        logger.notice("Moved aside unreadable file to \(destination.path(percentEncoded: false), privacy: .private)")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        let quarantined = names
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".\(pathExtension)") }
            .sorted()
        for name in quarantined.dropLast(limit) {
            try? FileManager.default.removeItem(at: directory.appending(path: name, directoryHint: .notDirectory))
        }
        return destination
    }

    /// `yyyyMMdd'T'HHmmss'Z'`（UTC）
    static func timestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02dT%02d%02d%02dZ",
            c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }
}

/// 状態の保存のログ（設計書 9 章）
let stateLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaReviewer", category: "WorkspaceKit.state")

/// 一時ファイルに書いてから置き換える（設計書 7.2）
enum AtomicFileWriter {
    static let temporarySuffix = ".tmp"

    /// `data` を `url` にアトミックに書く。ディレクトリがなければ作る。失敗したら一時ファイルを消し、元のファイルは残る。
    ///
    /// - Throws: `WorkspaceError.stateFileFailed`
    static func write(_ data: Data, to url: URL, afterWritingTemporaryFile: ((URL) throws -> Void)? = nil) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw WorkspaceError.stateFileFailed(errno: posixCode(of: error))
        }
        let temporary = directory.appending(
            path: ".\(url.lastPathComponent).\(UUID().uuidString)\(temporarySuffix)", directoryHint: .notDirectory
        )
        let temporaryPath = temporary.path(percentEncoded: false)
        let descriptor = open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw WorkspaceError.stateFileFailed(errno: errno)
        }
        var replaced = false
        defer {
            if !replaced { unlink(temporaryPath) }
        }
        do {
            try writeAll(data, to: descriptor)
            if fsync(descriptor) != 0 {
                throw WorkspaceError.stateFileFailed(errno: errno)
            }
        } catch {
            close(descriptor)
            throw error
        }
        if close(descriptor) != 0 {
            throw WorkspaceError.stateFileFailed(errno: errno)
        }
        do {
            try afterWritingTemporaryFile?(temporary)
        } catch {
            throw WorkspaceError.stateFileFailed(errno: posixCode(of: error))
        }
        guard rename(temporaryPath, url.path(percentEncoded: false)) == 0 else {
            throw WorkspaceError.stateFileFailed(errno: errno)
        }
        replaced = true
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let written = Foundation.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceError.stateFileFailed(errno: errno)
                }
                offset += written
            }
        }
    }

    /// エラーに含まれる POSIX のエラー番号。なければ EIO
    private static func posixCode(of error: any Error) -> Int32 {
        if case WorkspaceError.stateFileFailed(let code) = error { return code }
        if let posix = error as? POSIXError { return posix.code.rawValue }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        if let underlying, underlying.domain == NSPOSIXErrorDomain { return Int32(underlying.code) }
        return EIO
    }
}
