import AgentKit
import Foundation
import Testing
@testable import WorkspaceKit

/// 会話の記録と索引の読み書き（設計 6.5、7.2。T63）
@MainActor
struct AgentSessionStorageTests {
    let directory: StateTestDirectory
    let store: AgentSessionStore
    static let session = AgentSessionReference(provider: .claudeCode, id: "0f8e2a6c-1111-4222-8333-444455556666")
    /// 2026-12-03T01:02:03Z
    static let date = Date(timeIntervalSince1970: 1_796_259_723)

    init() throws {
        directory = try StateTestDirectory()
        store = AgentSessionStore(directoryURL: directory.url)
    }

    var transcriptURL: URL {
        store.transcriptURL(for: Self.session)!
    }

    var transcriptFile: TranscriptFile {
        TranscriptFile(url: transcriptURL, session: Self.session)
    }

    /// すべての種類の中身（往復を確かめる）
    static let entries: [TranscriptEntry] = [
        .turnStarted("turn-1", prompt: [
            .text("直して"),
            .reference(FileReference(path: "Sources/a.swift", lines: 3...5)),
            .reference(FileReference(path: "Sources", isDirectory: true)),
        ]),
        .messageChunk(ContentChunk(text: "了解", messageID: "m1")),
        .thoughtChunk(ContentChunk(text: "考え")),
        .toolCall(ToolCall(
            id: "tool-1", name: "Edit", kind: .edit, title: "a.swift", status: .inProgress,
            locations: [ToolCallLocation(path: "a.swift", line: 2)],
            content: [.edit(.replace(path: "a.swift", oldString: "a", newString: "b", replaceAll: true)), .text("ok")],
            rawInput: ["file_path": "a.swift", "n": 1]
        )),
        .toolCallUpdate(ToolCallUpdate(id: "tool-1", status: .failed, content: [.edit(.write(path: "b.swift", content: "x"))])),
        .plan(AgentPlan(entries: [AgentPlan.Entry(content: "読む", status: .completed)])),
        .permissionRequest(PermissionRequest(
            id: "request-1", toolCall: ToolCall(id: "tool-2", name: "Bash", kind: .execute, title: "ls"), options: [.allowOnce, .rejectAlways]
        )),
        .permissionDecision("request-1", .reject(always: false, reason: "やめて")),
        .permissionDecision("request-2", .allow(always: true, revisedEdit: .write(path: "c", content: "y"))),
        .permissionRequestResolved("request-3"),
        .turnEnded("turn-1", .error(message: nil)),
        .turnSummary(TurnSummaryRecord(
            turn: "turn-1", stopReason: .endTurn,
            start: .init(refName: "refs/miketa/w/s/1-turn-start", commit: String(repeating: "a", count: 40)),
            end: .init(refName: "refs/miketa/w/s/2-turn-end", commit: String(repeating: "b", count: 40)),
            comparison: .compared([.init(kind: .renamed, path: "new.swift", oldPath: "old.swift"), .init(kind: .added, path: "x")]),
            headChanged: true, excluded: ["big.bin"]
        )),
        .turnSummary(TurnSummaryRecord(
            turn: "turn-2", stopReason: .cancelled, start: nil, end: nil, comparison: .failed("boom"), headChanged: false, excluded: []
        )),
        .terminated(AgentTermination(reason: .signaled(9), diagnostics: "killed")),
        .unknown,
        .other,
    ]

    // MARK: 会話の記録

    @Test func transcriptRoundTrips() async throws {
        let records = Self.entries.enumerated().map { index, entry in
            TranscriptRecord(date: Self.date.addingTimeInterval(Double(index)), entry: entry)
        }
        try await transcriptFile.append(Array(records.prefix(3)))
        try await transcriptFile.append(Array(records.dropFirst(3)))

        let loaded = await transcriptFile.load()
        #expect(loaded.outcome == .loaded)
        #expect(loaded.skippedLines == 0)
        #expect(loaded.records == records)

        // 見出しは 1 行目だけ
        let lines = try #require(String(data: Data(contentsOf: transcriptURL), encoding: .utf8)).split(separator: "\n")
        #expect(lines.count == records.count + 1)
        let header = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(header["formatVersion"] as? Int == 1)
        #expect(header["provider"] as? String == "claude-code")
        #expect(header["sessionID"] as? String == Self.session.id.rawValue)
        #expect(lines.dropFirst().allSatisfy { !$0.contains("formatVersion") })
    }

    /// 受け取った行は JSON の値として埋め込み、読めない行は文字列にする
    @Test func rawIsEmbedded() async throws {
        let json = RawMessage(Data(#"{"type":"assistant","message":{"id":"m1"}}"#.utf8))
        let text = RawMessage(Data("not json".utf8))
        try await transcriptFile.append([
            TranscriptRecord(date: Self.date, entry: .unknown, raw: json),
            TranscriptRecord(date: Self.date, entry: .unknown, raw: text),
        ])
        let lines = try #require(String(data: Data(contentsOf: transcriptURL), encoding: .utf8)).split(separator: "\n")
        let first = try #require(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        let raw = try #require(first["raw"] as? [String: Any])
        #expect(raw["type"] as? String == "assistant")
        #expect(first["date"] as? String == "2026-12-03T01:02:03Z")
        let second = try #require(JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        #expect(second["raw"] as? String == "not json")

        let loaded = await transcriptFile.load()
        #expect(loaded.records.map(\.raw?.json) == [json.json, nil])
        #expect(loaded.records.last?.raw?.data == text.data)
    }

    /// 途中まで書いた行と知らない種類の行は飛ばす。途中まで書いた行の後にも追記できる
    @Test func unreadableLinesAreSkipped() async throws {
        let first = TranscriptRecord(date: Self.date, entry: .messageChunk(ContentChunk(text: "a")))
        try await transcriptFile.append([first])
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"date":"2026-12-03T01:02:03Z","entry":{"future":{}}}"# + "\n").utf8))
        try handle.write(contentsOf: Data(#"{"date":"2026-12-03T01:02:03Z","entry":{"messageChu"#.utf8))
        try handle.close()

        let second = TranscriptRecord(date: Self.date, entry: .messageChunk(ContentChunk(text: "b")))
        try await transcriptFile.append([second])

        let loaded = await transcriptFile.load()
        #expect(loaded.outcome == .loaded)
        #expect(loaded.records == [first, second])
        #expect(loaded.skippedLines == 2)
    }

    @Test(arguments: [
        #"{"formatVersion":2,"provider":"claude-code","sessionID":"x"}"#,
        #"{"provider":"claude-code"}"#,
        "garbage",
    ])
    func unreadableHeaderIsMovedAside(header: String) async throws {
        _ = try directory.makeDirectory("transcripts")
        try Data((header + "\n" + #"{"date":"2026-12-03T01:02:03Z","entry":{"unknown":{}}}"# + "\n").utf8).write(to: transcriptURL)

        let loaded = await transcriptFile.loadSynchronously(now: Self.date)

        #expect(loaded.records.isEmpty)
        guard case .quarantined(let movedTo) = loaded.outcome else {
            Issue.record("\(loaded.outcome)")
            return
        }
        #expect(movedTo.lastPathComponent == "\(Self.session.id.rawValue).unreadable-20261203T010203Z.jsonl")
        #expect(!FileManager.default.fileExists(atPath: transcriptURL.path(percentEncoded: false)))
    }

    @Test func missingTranscript() async {
        let loaded = await store.loadTranscript(Self.session)
        #expect(loaded.outcome == .missing)
        #expect(loaded.records.isEmpty)
    }

    /// ファイル名に使えない ID は記録しない
    @Test func unsafeSessionIDsAreNotRecorded() {
        for id in ["", ".hidden", "a/b", "../x", "a b", String(repeating: "a", count: 201)] {
            let reference = AgentSessionReference(provider: .claudeCode, id: AgentSessionID(id))
            #expect(store.transcriptURL(for: reference) == nil)
            #expect(store.recorder(for: reference) == nil)
        }
        #expect(transcriptURL.lastPathComponent == "\(Self.session.id.rawValue).jsonl")
        #expect(transcriptURL.deletingLastPathComponent().lastPathComponent == "transcripts")
    }

    /// 書き手は順に書き、読む前に書き終える
    @Test func recorderWritesInOrder() async throws {
        let recorder = try #require(store.recorder(for: Self.session))
        #expect(store.recorder(for: Self.session) === recorder)
        let records = (0..<50).map { TranscriptRecord(date: Self.date, entry: .messageChunk(ContentChunk(text: "\($0)"))) }
        for record in records {
            recorder.append(record)
        }
        let loaded = await store.loadTranscript(Self.session)
        #expect(loaded.records == records)
    }

    // MARK: 索引

    @Test func indexRoundTripsAndUpdatesInOrder() async throws {
        let first = AgentSessionRecord(provider: .claudeCode, id: "s1", createdAt: Self.date, updatedAt: Self.date)
        let second = AgentSessionRecord(provider: .claudeCode, id: "s2", title: "題", createdAt: Self.date, updatedAt: Self.date)
        store.updateIndex { $0.sessions.append(first) }
        store.updateIndex { $0.sessions.append(second) }
        store.updateIndex { $0.modify(first.reference) { $0.title = "最初" } }
        let index = await store.loadIndex()

        var expectedFirst = first
        expectedFirst.title = "最初"
        #expect(index.sessions == [expectedFirst, second])

        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.indexURL)) as? [String: Any])
        #expect(object["formatVersion"] as? Int == 1)
        let sessions = try #require(object["sessions"] as? [[String: Any]])
        #expect(sessions.first?["id"] as? String == "s1")
        #expect(sessions.first?["provider"] as? String == "claude-code")
        #expect(sessions.first?["createdAt"] as? String == "2026-12-03T01:02:03Z")
    }

    /// 読めない項目と同じ参照の 2 つ目以降を捨てる
    @Test func indexIsReadLeniently() async throws {
        try directory.write(#"""
            {"formatVersion": 1, "sessions": [
              {"provider": "claude-code", "id": "s1", "createdAt": "2026-12-03T01:02:03Z", "updatedAt": "2026-12-03T01:02:03.5Z", "extra": 1},
              {"provider": "claude-code", "id": "s2"},
              {"provider": "claude-code", "id": "s1", "title": "dup", "createdAt": "2026-12-03T01:02:03Z", "updatedAt": "2026-12-03T01:02:03Z"},
              "garbage",
              {"provider": "codex", "id": "s1", "title": "別のプロバイダ", "createdAt": "2026-12-03T01:02:03Z", "updatedAt": "2026-12-03T01:02:03Z"}
            ]}
            """#, to: "agent-sessions.json")
        let index = await store.loadIndex()
        #expect(index.sessions.map(\.reference) == [
            AgentSessionReference(provider: .claudeCode, id: "s1"),
            AgentSessionReference(provider: .codex, id: "s1"),
        ])
        #expect(index.sessions.first?.title == nil)
    }

    /// 未来の版の索引は退避し、空で読む。更新は新しいファイルに書く
    @Test func futureIndexIsMovedAside() async throws {
        try directory.write(#"{"formatVersion": 9, "sessions": []}"#, to: "agent-sessions.json")
        let record = AgentSessionRecord(provider: .claudeCode, id: "s1", createdAt: Self.date, updatedAt: Self.date)
        store.updateIndex { $0.sessions.append(record) }
        let index = await store.loadIndex()
        #expect(index.sessions == [record])
        #expect(directory.names().contains { $0.hasPrefix("agent-sessions.unreadable-") })
    }

    @Test func titleComesFromTheFirstTextLine() {
        #expect(AgentSessionRecord.title(from: [.reference(FileReference(path: "a")), .text("\n  直して  \n次の行")]) == "直して")
        #expect(AgentSessionRecord.title(from: [.text("   \n"), .text("二つ目")]) == "二つ目")
        #expect(AgentSessionRecord.title(from: [.reference(FileReference(path: "a"))]) == nil)
        let long = String(repeating: "あ", count: 100)
        #expect(AgentSessionRecord.title(from: [.text(long)]) == String(repeating: "あ", count: 80) + "…")
    }

    // MARK: ウィンドウの状態

    @Test func windowStateKeepsTheSession() async throws {
        let file = StateFile<WindowState>(url: directory.file("window-state.json"))
        var state = WindowState()
        state.agent = AgentAreaState(session: Self.session)
        try await file.save(state)
        #expect(await file.load().value == state)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any])
        let agent = try #require(object["agent"] as? [String: Any])
        let session = try #require(agent["session"] as? [String: Any])
        #expect(session["id"] as? String == Self.session.id.rawValue)
        #expect(session["provider"] as? String == "claude-code")

        // セッションがなければ session を書かない
        try await file.save(WindowState())
        let empty = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any])
        #expect((empty["agent"] as? [String: Any])?.isEmpty == true)
    }

    /// T62 までのファイル（`agent` がない）と、読めない `agent` は、セッションなしで読む
    @Test(arguments: [
        #"{"formatVersion": 1, "layout": {"selectedNavigator": "files"}}"#,
        #"{"formatVersion": 1, "layout": {"selectedNavigator": "files"}, "agent": {"session": {"id": 3}}}"#,
        #"{"formatVersion": 1, "layout": {"selectedNavigator": "files"}, "agent": "x"}"#,
    ])
    func windowStateWithoutAgentIsRead(text: String) async throws {
        try directory.write(text, to: "window-state.json")
        let loaded = await StateFile<WindowState>(url: directory.file("window-state.json")).load()
        #expect(loaded.outcome == .loaded)
        #expect(loaded.value.agent == AgentAreaState())
        #expect(loaded.value.layout.selectedNavigator == "files")
    }
}
