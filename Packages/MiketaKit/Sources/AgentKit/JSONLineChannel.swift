import Foundation
import os

/// 行単位の送受信の抽象（設計書 6.3）。macOS では `LongRunningProcess` を包んだ実装を `AgentClaudeCode` と
/// `AgentCodex` が作る。将来の iOS のリモートホストでは、ソケットなどの上に作る
public protocol LineTransport: Sendable {
    /// 受け取った行（改行を含まない）。相手が閉じたら終わる。送受信の失敗はエラーで終わる
    var incomingLines: AsyncThrowingStream<Data, any Error> { get }
    /// 1 行を送る。`line` は改行を含まず、改行は実装が足す
    func send(line: Data) async throws
    /// 送信の側を閉じる
    func close() async
}

/// 受け取ったメッセージの種類。`MessageRouting` が決める
public enum MessageClassification: Sendable, Hashable {
    /// こちらの要求への応答
    case response(MessageID)
    /// 相手からの要求（応答を返す）
    case request(MessageID)
    /// 通知（応答を返さない）
    case notification
}

/// メッセージから種類と ID を取り出す方法（設計書 6.3）。JSON-RPC 形式と Claude Code の制御プロトコルで
/// ID の位置が違うので、プロバイダごとに作る
public protocol MessageRouting: Sendable {
    /// 種類を決める。知らない形なら nil（未知のメッセージとして渡す）
    func classify(_ message: JSONValue) -> MessageClassification?
}

/// JSON-RPC 2.0 の形（`id`、`method`、`result`、`error`）。Codex の app-server が使う
public struct JSONRPCRouting: MessageRouting {
    public init() {}

    public func classify(_ message: JSONValue) -> MessageClassification? {
        guard case .object(let object) = message else { return nil }
        let id = object["id"].flatMap(MessageID.init)
        if object["method"]?.stringValue != nil {
            return id.map(MessageClassification.request) ?? .notification
        }
        if let id, object["result"] != nil || object["error"] != nil {
            return .response(id)
        }
        return nil
    }
}

/// 受け取ったメッセージのうち、応答でないもの
public enum IncomingMessage: Sendable, Hashable {
    /// 通知
    case notification(JSONValue, raw: RawMessage)
    /// 相手からの要求。応答は `JSONLineChannel.send` で返す
    case request(MessageID, JSONValue, raw: RawMessage)
    /// JSON として読めない行、知らない形の行、待っていない ID の応答。捨てずに渡す（AG-28）
    case unknown(raw: RawMessage)
}

/// `JSONLineChannel` のエラー
public enum JSONLineChannelError: Error, Sendable, Hashable {
    /// 送受信が閉じた（相手が閉じた、失敗した、`close` した）。応答を待つ要求もこれで失敗する
    case closed
    /// 送ろうとしたメッセージが 1 行でない
    case messageContainsNewline
    /// 同じ ID の要求が応答を待っている
    case duplicateRequestID(MessageID)
}

/// 改行区切り JSON の送受信と、要求と応答の対応付け（設計書 6.3）。JSON-RPC 形式と Claude Code の制御
/// プロトコルの両方の土台にする。
///
/// - 送信は呼んだ順に 1 つずつ行う（行が混ざらない）。
/// - 受け取った行は `routing` で分ける。こちらの要求への応答は `request` の戻り値に、それ以外は `incoming` に渡す。
/// - 送受信が閉じたら、応答を待つ要求を `JSONLineChannelError.closed` で失敗させ、`incoming` を終える。
public actor JSONLineChannel {
    private let transport: any LineTransport
    private let routing: any MessageRouting
    private var pending: [MessageID: CheckedContinuation<RawMessage, any Error>] = [:]
    private var sendTail: Task<Void, Never>?
    private var isClosed = false
    private var readTask: Task<Void, Never>?

    /// 通知と相手からの要求、未知のメッセージ
    public nonisolated let incoming: AsyncStream<IncomingMessage>
    private let incomingContinuation: AsyncStream<IncomingMessage>.Continuation

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit", category: "AgentKit.channel")

    public init(transport: any LineTransport, routing: any MessageRouting) {
        self.transport = transport
        self.routing = routing
        (incoming, incomingContinuation) = AsyncStream.makeStream()
    }

    /// 受信を始める。`incoming` を読む側の準備ができてから呼ぶ。2 回目からは何もしない
    public func start() {
        guard readTask == nil, !isClosed else { return }
        let lines = transport.incomingLines
        readTask = Task { [weak self] in
            do {
                for try await line in lines {
                    await self?.receive(line)
                }
            } catch {
                Self.logger.error("The transport failed: \(String(describing: error), privacy: .private)")
            }
            await self?.shutDown()
        }
    }

    /// 応答を待たずに送る（通知、相手の要求への応答）
    public func send(_ message: Data) async throws {
        guard !message.contains(0x0A) else { throw JSONLineChannelError.messageContainsNewline }
        guard !isClosed else { throw JSONLineChannelError.closed }
        try await enqueueSend(message).value.get()
    }

    /// 要求を送り、応答を待つ。応答のバイト列を返す（読み方は呼び出し側が決める）。
    /// 待つ Task がキャンセルされたら `CancellationError` を投げ、遅れて届いた応答は `incoming` に未知として渡す
    public func request(id: MessageID, _ message: Data) async throws -> RawMessage {
        guard !message.contains(0x0A) else { throw JSONLineChannelError.messageContainsNewline }
        guard !isClosed else { throw JSONLineChannelError.closed }
        guard pending[id] == nil else { throw JSONLineChannelError.duplicateRequestID(id) }
        try Task.checkCancellation()
        // 中断する前に送信の列へ入れる。後から呼んだ send に追い越されないようにする
        let sending = enqueueSend(message)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                Task {
                    if case .failure(let error) = await sending.value {
                        fail(id, with: error)
                    }
                }
            }
        } onCancel: {
            Task { await self.fail(id, with: CancellationError()) }
        }
    }

    /// 送信の側を閉じ、応答を待つ要求を失敗させる。受信は相手が閉じるまで続く
    public func close() async {
        await transport.close()
        failPending()
    }

    /// 応答を待っている要求の数（テスト用）
    var pendingRequestCount: Int { pending.count }

    /// 送信の列に何か入ったことがあるか（テスト用）
    var hasQueuedSend: Bool { sendTail != nil }

    // MARK: 送信

    /// 前の送信が終わってから送る Task を作り、送信の列の最後につなぐ。actor の再入で順が入れ替わらないよう、
    /// 中断せずに（呼んだ時点で）列へ入れる
    private func enqueueSend(_ message: Data) -> Task<Result<Void, any Error>, Never> {
        let previous = sendTail
        let transport = transport
        let task = Task<Result<Void, any Error>, Never> {
            await previous?.value
            do {
                try await transport.send(line: message)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        sendTail = Task { _ = await task.value }
        return task
    }

    // MARK: 受信

    private func receive(_ line: Data) {
        let raw = RawMessage(line)
        guard let value = JSONValue(parsing: line), let classification = routing.classify(value) else {
            Self.logger.debug("Received an unknown message of \(line.count, privacy: .public) bytes")
            incomingContinuation.yield(.unknown(raw: raw))
            return
        }
        switch classification {
        case .response(let id):
            if let continuation = pending.removeValue(forKey: id) {
                continuation.resume(returning: raw)
            } else {
                Self.logger.debug("Received a response to an unknown request")
                incomingContinuation.yield(.unknown(raw: raw))
            }
        case .request(let id):
            incomingContinuation.yield(.request(id, value, raw: raw))
        case .notification:
            incomingContinuation.yield(.notification(value, raw: raw))
        }
    }

    private func fail(_ id: MessageID, with error: any Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func failPending() {
        let waiting = pending
        pending = [:]
        for continuation in waiting.values {
            continuation.resume(throwing: JSONLineChannelError.closed)
        }
    }

    private func shutDown() {
        isClosed = true
        failPending()
        incomingContinuation.finish()
    }
}
