@testable import AgentKit
import Foundation
import Synchronization
import Testing

/// テストの送受信。送った行を記録し、受け取る行をテストから流す
final class FakeLineTransport: LineTransport {
    let incomingLines: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation
    private let state = Mutex(State())

    private struct State {
        var sent: [Data] = []
        var sentWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var isClosed = false
        var sendDelay: Duration?
        var failsSending = false
    }

    init() {
        (incomingLines, continuation) = AsyncThrowingStream.makeStream()
    }

    var sentLines: [String] { state.withLock { $0.sent.map { String(decoding: $0, as: UTF8.self) } } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    /// 送信を遅らせる（直列になることを確かめる）
    func setSendDelay(_ delay: Duration?) { state.withLock { $0.sendDelay = delay } }
    func setFailsSending(_ fails: Bool) { state.withLock { $0.failsSending = fails } }

    func send(line: Data) async throws {
        let (delay, fails) = state.withLock { ($0.sendDelay, $0.failsSending) }
        if let delay { try? await Task.sleep(for: delay) }
        if fails { throw JSONLineChannelError.closed }
        let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.sent.append(line)
            let count = state.sent.count
            let ready = state.sentWaiters.filter { $0.count <= count }.map(\.continuation)
            state.sentWaiters.removeAll { $0.count <= count }
            return ready
        }
        for waiter in ready { waiter.resume() }
    }

    func close() async {
        state.withLock { $0.isClosed = true }
    }

    /// 相手から 1 行届ける
    func deliver(_ line: String) {
        continuation.yield(Data(line.utf8))
    }

    /// 相手が閉じる
    func finish(throwing error: (any Error)? = nil) {
        continuation.finish(throwing: error)
    }

    /// `count` 行が送られるまで待つ
    func waitForSent(count: Int) async {
        await withCheckedContinuation { continuation in
            let isReady = state.withLock { state in
                if state.sent.count >= count { return true }
                state.sentWaiters.append((count, continuation))
                return false
            }
            if isReady { continuation.resume() }
        }
    }
}

/// テストの経路: `{"kind":"response","id":…}`、`{"kind":"request","id":…}`、`{"kind":"notification"}`
struct TestRouting: MessageRouting {
    func classify(_ message: JSONValue) -> MessageClassification? {
        let id = message["id"].flatMap(MessageID.init)
        switch message["kind"]?.stringValue {
        case "response": return id.map(MessageClassification.response)
        case "request": return id.map(MessageClassification.request)
        case "notification": return .notification
        default: return nil
        }
    }
}

struct JSONLineChannelTests {
    func makeChannel() async -> (JSONLineChannel, FakeLineTransport) {
        let transport = FakeLineTransport()
        let channel = JSONLineChannel(transport: transport, routing: TestRouting())
        await channel.start()
        return (channel, transport)
    }

    static func text(_ raw: RawMessage) -> String { String(decoding: raw.data, as: UTF8.self) }

    // MARK: 要求と応答

    @Test func responsesAreMatchedToRequestsInAnyOrder() async throws {
        let (channel, transport) = await makeChannel()
        async let first = channel.request(id: .integer(1), Data(#"{"q":1}"#.utf8))
        async let second = channel.request(id: .string("b"), Data(#"{"q":2}"#.utf8))
        await transport.waitForSent(count: 2)
        // 応答の順は要求と逆
        transport.deliver(#"{"kind":"response","id":"b","answer":2}"#)
        transport.deliver(#"{"kind":"response","id":1,"answer":1}"#)
        #expect(Self.text(try await first) == #"{"kind":"response","id":1,"answer":1}"#)
        #expect(Self.text(try await second) == #"{"kind":"response","id":"b","answer":2}"#)
    }

    @Test func responseWithUnknownIDIsPassedAsUnknown() async throws {
        let (channel, transport) = await makeChannel()
        transport.deliver(#"{"kind":"response","id":99}"#)
        transport.finish()
        var messages: [IncomingMessage] = []
        for await message in channel.incoming { messages.append(message) }
        #expect(messages == [.unknown(raw: RawMessage(Data(#"{"kind":"response","id":99}"#.utf8)))])
    }

    @Test func pendingRequestsFailWhenTheTransportCloses() async throws {
        let (channel, transport) = await makeChannel()
        let response = Task { try await channel.request(id: .integer(1), Data("{}".utf8)) }
        await transport.waitForSent(count: 1)
        transport.finish()
        await #expect(throws: JSONLineChannelError.closed) { try await response.value }
        // 閉じた後の要求と送信もすぐ失敗する
        for await _ in channel.incoming {}
        await #expect(throws: JSONLineChannelError.closed) {
            try await channel.request(id: .integer(2), Data("{}".utf8))
        }
        await #expect(throws: JSONLineChannelError.closed) {
            try await channel.send(Data("{}".utf8))
        }
    }

    @Test func pendingRequestsFailWhenTheTransportFails() async throws {
        let (channel, transport) = await makeChannel()
        let response = Task { try await channel.request(id: .integer(1), Data("{}".utf8)) }
        await transport.waitForSent(count: 1)
        transport.finish(throwing: CocoaError(.fileReadUnknown))
        await #expect(throws: JSONLineChannelError.closed) { try await response.value }
    }

    @Test func closingFailsPendingRequestsAndClosesTheTransport() async throws {
        let (channel, transport) = await makeChannel()
        let response = Task { try await channel.request(id: .integer(1), Data("{}".utf8)) }
        await transport.waitForSent(count: 1)
        await channel.close()
        await #expect(throws: JSONLineChannelError.closed) { try await response.value }
        #expect(transport.isClosed)
    }

    @Test func failedSendFailsTheRequest() async throws {
        let (channel, transport) = await makeChannel()
        transport.setFailsSending(true)
        await #expect(throws: JSONLineChannelError.closed) {
            try await channel.request(id: .integer(1), Data("{}".utf8))
        }
        // 同じ ID をもう一度使える
        transport.setFailsSending(false)
        async let response = channel.request(id: .integer(1), Data("{}".utf8))
        await transport.waitForSent(count: 1)
        transport.deliver(#"{"kind":"response","id":1}"#)
        _ = try await response
    }

    @Test func duplicateRequestIDIsRejected() async throws {
        let (channel, transport) = await makeChannel()
        async let first = channel.request(id: .integer(7), Data("{}".utf8))
        await transport.waitForSent(count: 1)
        await #expect(throws: JSONLineChannelError.duplicateRequestID(.integer(7))) {
            try await channel.request(id: .integer(7), Data("{}".utf8))
        }
        transport.deliver(#"{"kind":"response","id":7}"#)
        _ = try await first
    }

    @Test func cancellingARequestStopsWaiting() async throws {
        let (channel, transport) = await makeChannel()
        let task = Task { try await channel.request(id: .integer(1), Data("{}".utf8)) }
        await transport.waitForSent(count: 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // 遅れて届いた応答は未知として渡す
        transport.deliver(#"{"kind":"response","id":1}"#)
        transport.finish()
        var messages: [IncomingMessage] = []
        for await message in channel.incoming { messages.append(message) }
        #expect(messages.count == 1)
    }

    // MARK: 振り分け

    @Test func notificationsAndRequestsFromThePeerAreDelivered() async throws {
        let (channel, transport) = await makeChannel()
        transport.deliver(#"{"kind":"notification","text":"こんにちは"}"#)
        transport.deliver(#"{"kind":"request","id":"r1","tool":"Edit"}"#)
        transport.finish()
        var messages: [IncomingMessage] = []
        for await message in channel.incoming { messages.append(message) }
        #expect(messages.count == 2)
        guard case .notification(let value, let raw) = messages[0] else {
            Issue.record("Expected a notification: \(messages[0])")
            return
        }
        #expect(value["text"] == "こんにちは")
        #expect(Self.text(raw) == #"{"kind":"notification","text":"こんにちは"}"#)
        guard case .request(let id, let request, _) = messages[1] else {
            Issue.record("Expected a request: \(messages[1])")
            return
        }
        #expect(id == .string("r1"))
        #expect(request["tool"] == "Edit")
    }

    @Test func unreadableAndUnknownLinesArePassedAndReadingContinues() async throws {
        let (channel, transport) = await makeChannel()
        transport.deliver("not json")
        transport.deliver(#"{"kind":"mystery","id":1}"#)
        transport.deliver(#"[1,2,3]"#)
        transport.deliver(#"{"kind":"notification"}"#)
        transport.finish()
        var messages: [IncomingMessage] = []
        for await message in channel.incoming { messages.append(message) }
        #expect(messages == [
            .unknown(raw: RawMessage(Data("not json".utf8))),
            .unknown(raw: RawMessage(Data(#"{"kind":"mystery","id":1}"#.utf8))),
            .unknown(raw: RawMessage(Data("[1,2,3]".utf8))),
            .notification(["kind": "notification"], raw: RawMessage(Data(#"{"kind":"notification"}"#.utf8))),
        ])
    }

    // MARK: 送信

    @Test func sendsAreSerializedInCallOrder() async throws {
        let (channel, transport) = await makeChannel()
        transport.setSendDelay(.milliseconds(5))
        // 呼んだ順に、前の送信が終わってから送る
        for index in 0..<20 {
            try await channel.send(Data(#"{"n":\#(index)}"#.utf8))
        }
        #expect(transport.sentLines == (0..<20).map { #"{"n":\#($0)}"# })

        // 並行に呼んでも、行が混ざらず、すべて届く
        await withTaskGroup(of: Void.self) { group in
            for index in 20..<40 {
                group.addTask { try? await channel.send(Data(#"{"n":\#(index)}"#.utf8)) }
            }
        }
        #expect(Set(transport.sentLines) == Set((0..<40).map { #"{"n":\#($0)}"# }))
    }

    @Test func requestsAndSendsKeepTheirCallOrder() async throws {
        let (channel, transport) = await makeChannel()
        // 最初の送信を止めておき、その間に要求と送信を呼ぶ
        transport.setSendDelay(.milliseconds(200))
        let first = Task { try await channel.send(Data(#"{"n":0}"#.utf8)) }
        while await !channel.hasQueuedSend {
            await Task.yield()
        }
        let request = Task { try await channel.request(id: .integer(1), Data(#"{"n":1}"#.utf8)) }
        while await channel.pendingRequestCount == 0 {
            await Task.yield()
        }
        try await channel.send(Data(#"{"n":2}"#.utf8))
        try await first.value
        #expect(transport.sentLines == [#"{"n":0}"#, #"{"n":1}"#, #"{"n":2}"#])
        transport.deliver(#"{"kind":"response","id":1}"#)
        _ = try await request.value
    }

    @Test func messagesWithNewlinesAreRejected() async throws {
        let (channel, _) = await makeChannel()
        await #expect(throws: JSONLineChannelError.messageContainsNewline) {
            try await channel.send(Data("{\n}".utf8))
        }
    }

    // MARK: JSON-RPC

    @Test func jsonRPCRoutingClassifiesMessages() {
        let routing = JSONRPCRouting()
        #expect(routing.classify(["jsonrpc": "2.0", "id": 1, "result": [:]]) == .response(.integer(1)))
        #expect(routing.classify(["id": "a", "error": ["code": -1]]) == .response(.string("a")))
        #expect(routing.classify(["id": 2, "method": "item/fileChange/requestApproval"]) == .request(.integer(2)))
        #expect(routing.classify(["method": "turn/started", "params": [:]]) == .notification)
        #expect(routing.classify(["id": 3]) == nil)
        #expect(routing.classify("text") == nil)
    }
}
