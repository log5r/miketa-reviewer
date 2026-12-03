import Foundation
import Testing
@testable import WorkspaceKit

/// 信頼の記録（`trust.json`）の読み書き（仕様 WS-07、設計書 7.3）。
@MainActor
struct WorkspaceTrustStoreTests {
    private let directory: StateTestDirectory
    private let storage: StateStorage
    private let store: WorkspaceTrustStore

    /// 2026-12-03T01:02:03Z
    private nonisolated static let sampleDate = Date(timeIntervalSince1970: 1_796_259_723)

    init() throws {
        directory = try StateTestDirectory()
        storage = StateStorage(rootURL: try directory.makeDirectory("State"))
        let date = Self.sampleDate
        store = WorkspaceTrustStore(storage: storage, now: { date })
    }

    private func write(_ text: String) throws {
        try Data(text.utf8).write(to: storage.trustFileURL)
    }

    private func readTrustFile() -> String? {
        FileManager.default.contents(atPath: storage.trustFileURL.path(percentEncoded: false)).map { String(decoding: $0, as: UTF8.self) }
    }

    private static let project = WorkspaceID(normalizedPath: "/Users/example/Project")
    private static let other = WorkspaceID(normalizedPath: "/Users/example/Other")

    // MARK: - 往復

    @Test func usesTrustFileInStateRoot() {
        #expect(store.fileURL == storage.trustFileURL)
        #expect(store.fileURL.lastPathComponent == "trust.json")
    }

    @Test func missingFileIsUndetermined() async {
        #expect(await store.decision(for: Self.project) == nil)
        // 読むだけではファイルを作らない
        #expect(readTrustFile() == nil)
    }

    @Test func recordedDecisionsRoundTrip() async throws {
        try await store.record(.trusted, for: Self.project)
        try await store.record(.restricted, for: Self.other)

        #expect(await store.decision(for: Self.project) == .trusted)
        #expect(await store.decision(for: Self.other) == .restricted)
        #expect(await store.decision(for: WorkspaceID(normalizedPath: "/Users/example/Unknown")) == nil)

        // 別のストア（再起動後）でも同じ判定を読める
        let reopened = WorkspaceTrustStore(storage: storage)
        #expect(await reopened.decision(for: Self.project) == .trusted)
        #expect(await reopened.decision(for: Self.other) == .restricted)
    }

    @Test func fileHasVersionPathKeysAndUTCDates() async throws {
        try await store.record(.trusted, for: Self.project)

        let text = try #require(readTrustFile())
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["formatVersion"] as? Int == TrustRecords.formatVersion)
        let workspaces = try #require(object["workspaces"] as? [String: Any])
        let entry = try #require(workspaces["/Users/example/Project"] as? [String: Any])
        #expect(entry["decision"] as? String == "trusted")
        #expect(entry["decidedAt"] as? String == "2026-12-03T01:02:03Z")
    }

    @Test func recordingAgainReplacesDecision() async throws {
        try await store.record(.restricted, for: Self.project)
        try await store.record(.trusted, for: Self.project)

        #expect(await store.decision(for: Self.project) == .trusted)
        let records = await StateFile<TrustRecords>(url: storage.trustFileURL).load().value
        #expect(records.workspaces.count == 1)
    }

    // MARK: - 正規化パスでの照合

    /// 別のパス表記（シンボリックリンク、`..`、末尾のスラッシュ、大文字小文字）でも、正規化パスで同じ判定になる。
    @Test func differentSpellingsOfSamePathShareDecision() async throws {
        let project = try directory.makeDirectory("Project")
        _ = try directory.makeDirectory("Other")
        let link = directory.file("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)
        let base = directory.url.path(percentEncoded: false)
        let root = base.hasSuffix("/") ? String(base.dropLast()) : base

        try await store.record(.trusted, for: try WorkspaceID(folder: project))

        var spellings = [
            link,
            URL(filePath: root + "/Other/../Project", directoryHint: .notDirectory),
            URL(filePath: root + "/Project/", directoryHint: .isDirectory),
            URL(filePath: root + "/Project", directoryHint: .notDirectory),
        ]
        let caseSensitive = try directory.url
            .resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        if caseSensitive == false {
            spellings.append(URL(filePath: root + "/PROJECT", directoryHint: .notDirectory))
        }
        for url in spellings {
            #expect(await store.decision(for: try WorkspaceID(folder: url)) == .trusted, "\(url.path(percentEncoded: false))")
        }
    }

    /// 親フォルダの判定は子のフォルダに及ばない。
    @Test func parentDecisionDoesNotApplyToChild() async throws {
        let parent = try directory.makeDirectory("Parent")
        let child = try directory.makeDirectory("Parent/Child")

        try await store.record(.trusted, for: try WorkspaceID(folder: parent))

        #expect(await store.decision(for: try WorkspaceID(folder: child)) == nil)
    }

    // MARK: - 読めない記録は未確認（信頼済みにしない）

    @Test(arguments: [
        "{not json",
        "",
        "[1, 2]",
        #"{"workspaces": {"/Users/example/Project": {"decision": "trusted"}}}"#,                       // formatVersion がない
        #"{"formatVersion": "1", "workspaces": {"/Users/example/Project": {"decision": "trusted"}}}"#,  // 版が数でない
        #"{"formatVersion": 0, "workspaces": {"/Users/example/Project": {"decision": "trusted"}}}"#,
    ])
    func malformedFileIsUndeterminedAndMovedAside(contents: String) async throws {
        try write(contents)

        #expect(await store.decision(for: Self.project) == nil)
        #expect(readTrustFile() == nil)
        #expect(directory.names(in: storage.rootURL).contains { $0.hasPrefix("trust.unreadable-") })
    }

    @Test func futureVersionIsUndeterminedAndMovedAside() async throws {
        let original = #"{"formatVersion": 99, "workspaces": {"/Users/example/Project": {"decision": "trusted"}}}"#
        try write(original)

        #expect(await store.decision(for: Self.project) == nil)
        let quarantined = try #require(directory.names(in: storage.rootURL).first { $0.hasPrefix("trust.unreadable-") })
        #expect(directory.read("State/\(quarantined)") == original)
    }

    /// 項目単位で読めない記録（判定が欠けている、知らない値、型が違う）は、その項目だけ未確認になる。
    @Test func unreadableEntriesAreUndeterminedWhileOthersAreKept() async throws {
        try write("""
        {"formatVersion": 1, "workspaces": {
          "/a": {"decision": "trusted", "decidedAt": "2026-12-03T01:02:03Z"},
          "/b": {"decision": "maybe"},
          "/c": {"decidedAt": "2026-12-03T01:02:03Z"},
          "/d": {"decision": true},
          "/e": "trusted",
          "/f": {"decision": "restricted", "decidedAt": "yesterday"}
        }}
        """)

        #expect(await store.decision(for: WorkspaceID(normalizedPath: "/a")) == .trusted)
        for path in ["/b", "/c", "/d", "/e"] {
            #expect(await store.decision(for: WorkspaceID(normalizedPath: path)) == nil, "\(path)")
        }
        #expect(await store.decision(for: WorkspaceID(normalizedPath: "/f")) == .restricted)
        // 項目単位の読み飛ばしでは、ファイルを退避しない
        #expect(readTrustFile() != nil)
    }

    @Test func workspacesOfWrongTypeAreUndetermined() async throws {
        try write(#"{"formatVersion": 1, "workspaces": ["/Users/example/Project"]}"#)
        #expect(await store.decision(for: Self.project) == nil)
    }

    /// 権限などで読めないファイルは未確認として扱い、記録しようとしても上書きしない（既存の記録を消さない）。
    @Test func unreadableFileIsUndeterminedAndNotOverwritten() async throws {
        try await store.record(.trusted, for: Self.other)
        let original = try #require(readTrustFile())
        let path = storage.trustFileURL.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

        #expect(await store.decision(for: Self.other) == nil)
        await #expect(throws: WorkspaceError.self) {
            try await store.record(.trusted, for: Self.project)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        #expect(readTrustFile() == original)
        #expect(await store.decision(for: Self.other) == .trusted)
        #expect(await store.decision(for: Self.project) == nil)
    }

    /// 壊れたファイルを退避した後の記録は、その項目だけの新しいファイルを書く。
    @Test func recordingAfterQuarantineWritesFreshFile() async throws {
        try write("{broken")

        try await store.record(.restricted, for: Self.project)

        #expect(await store.decision(for: Self.project) == .restricted)
        #expect(directory.names(in: storage.rootURL).contains { $0.hasPrefix("trust.unreadable-") })
    }

    @Test func writeFailureIsReported() async throws {
        let readOnly = try directory.makeDirectory("ReadOnly")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path(percentEncoded: false)) }
        let store = WorkspaceTrustStore(storage: StateStorage(rootURL: readOnly))

        await #expect(throws: WorkspaceError.stateFileFailed(errno: EACCES)) {
            try await store.record(.trusted, for: Self.project)
        }
        #expect(await store.decision(for: Self.project) == nil)
    }

    // MARK: - 同時の記録

    /// 複数のウィンドウから同時に記録しても、項目を失わない。
    @Test func concurrentRecordsAreAllKept() async throws {
        let ids = (0..<40).map { WorkspaceID(normalizedPath: "/Users/example/Project\($0)") }

        let store = store
        // 前の記録を待たずに、すべての記録を始める
        let tasks = ids.enumerated().map { index, id in
            Task { try await store.record(index.isMultiple(of: 2) ? .trusted : .restricted, for: id) }
        }
        for task in tasks {
            try await task.value
        }

        let records = await StateFile<TrustRecords>(url: storage.trustFileURL).load()
        #expect(records.outcome == .loaded)
        #expect(records.value.workspaces.count == ids.count)
        for (index, id) in ids.enumerated() {
            #expect(await store.decision(for: id) == (index.isMultiple(of: 2) ? .trusted : .restricted))
        }
    }

    /// 記録の前にファイルを読み直すので、ほかのストア（ほかのプロセス）が書いた項目も残る。
    @Test func recordingKeepsEntriesWrittenByAnotherStore() async throws {
        let another = WorkspaceTrustStore(storage: storage)
        try await another.record(.trusted, for: Self.other)

        try await store.record(.restricted, for: Self.project)

        #expect(await another.decision(for: Self.other) == .trusted)
        #expect(await another.decision(for: Self.project) == .restricted)
    }

    // MARK: - 取り消し（T34）

    /// 記録を消すと未確認に戻る。ほかのフォルダの記録は残る
    @Test func removingDecisionKeepsOtherEntries() async throws {
        try await store.record(.trusted, for: Self.project)
        try await store.record(.restricted, for: Self.other)

        try await store.removeDecision(for: Self.project)

        #expect(await store.decision(for: Self.project) == nil)
        #expect(await store.decision(for: Self.other) == .restricted)
    }

    /// 記録もファイルもなければ、何も書かない
    @Test func removingMissingDecisionDoesNotWrite() async throws {
        try await store.removeDecision(for: Self.project)
        #expect(readTrustFile() == nil)
    }

    /// 読めないファイルは、消すときも上書きしない
    @Test func removingFromUnreadableFileFailsWithoutOverwriting() async throws {
        try write("{}")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storage.trustFileURL.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storage.trustFileURL.path(percentEncoded: false)) }

        await #expect(throws: WorkspaceError.self) {
            try await store.removeDecision(for: Self.project)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storage.trustFileURL.path(percentEncoded: false))
        #expect(readTrustFile() == "{}")
    }

    @Test func trustStateFromDecision() {
        #expect(WorkspaceTrust(nil) == .undetermined)
        #expect(WorkspaceTrust(.restricted) == .restricted)
        #expect(WorkspaceTrust(.trusted) == .trusted)
    }
}

/// `WorkspaceSession` の信頼の状態（設計書 2.5）。
@MainActor
struct WorkspaceSessionTrustTests {
    private let directory: StateTestDirectory
    private let storage: StateStorage
    private let store: WorkspaceTrustStore
    private let id = WorkspaceID(normalizedPath: "/private/tmp/Example")

    init() throws {
        directory = try StateTestDirectory()
        storage = StateStorage(rootURL: try directory.makeDirectory("State"))
        store = WorkspaceTrustStore(storage: storage)
    }

    private func makeSession(binding: WorkspaceTrustBinding?) -> WorkspaceSession {
        WorkspaceSession(
            rootURL: URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory),
            host: FakeWorkspaceHost(), clock: ManualClock(), trust: binding,
            makeTextDocument: FakeTextDocumentFactory().make
        )
    }

    private func makeSession() -> WorkspaceSession {
        makeSession(binding: WorkspaceTrustBinding(store: store, workspaceID: id))
    }

    @Test func startsUndetermined() {
        let session = makeSession()
        #expect(session.trust == .undetermined)
        #expect(!session.isTrusted)
    }

    @Test func withoutRecordStaysUndetermined() async {
        let session = makeSession()
        await session.loadTrust()
        #expect(session.trust == .undetermined)
        #expect(!session.isTrusted)
    }

    @Test(arguments: [TrustDecision.trusted, .restricted])
    func loadsRecordedDecision(decision: TrustDecision) async throws {
        try await store.record(decision, for: id)
        let session = makeSession()

        await session.loadTrust()

        #expect(session.trust == WorkspaceTrust(decision))
        #expect(session.isTrusted == (decision == .trusted))
    }

    @Test func brokenRecordIsUndetermined() async throws {
        try Data(#"{"formatVersion": 2, "workspaces": {"/private/tmp/Example": {"decision": "trusted"}}}"#.utf8)
            .write(to: storage.trustFileURL)
        let session = makeSession()

        await session.loadTrust()

        #expect(session.trust == .undetermined)
    }

    /// 信頼済みへの切り替えが記録され、状態が変わる。次に開くセッションも信頼済みになる。
    @Test func switchingToTrustedIsRecordedAndChangesState() async throws {
        try await store.record(.restricted, for: id)
        let session = makeSession()
        await session.loadTrust()
        #expect(session.trust == .restricted)

        try await session.decideTrust(.trusted)

        #expect(session.trust == .trusted)
        #expect(session.isTrusted)
        #expect(await store.decision(for: id) == .trusted)
        let reopened = makeSession()
        await reopened.loadTrust()
        #expect(reopened.isTrusted)
    }

    @Test func restrictedDecisionIsRecorded() async throws {
        let session = makeSession()
        try await session.decideTrust(.restricted)
        #expect(session.trust == .restricted)
        #expect(await store.decision(for: id) == .restricted)
    }

    /// 判定の後に読み終えた記録で、状態を上書きしない。
    @Test func loadingAfterDecisionDoesNotOverrideIt() async throws {
        let session = makeSession()
        let loading = Task { await session.loadTrust() }
        try await session.decideTrust(.trusted)
        await loading.value
        #expect(session.trust == .trusted)

        // 判定の後に呼んでも読み直さない
        await session.loadTrust()
        #expect(session.trust == .trusted)
    }

    /// 記録に失敗しても、このセッションの状態は選んだとおりにする（次に開くときは未確認）。
    @Test func failureToRecordStillChangesStateButIsReported() async throws {
        let readOnly = try directory.makeDirectory("ReadOnly")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path(percentEncoded: false)) }
        let failingStore = WorkspaceTrustStore(storage: StateStorage(rootURL: readOnly))
        let session = makeSession(binding: WorkspaceTrustBinding(store: failingStore, workspaceID: id))

        await #expect(throws: WorkspaceError.self) {
            try await session.decideTrust(.trusted)
        }

        #expect(session.trust == .trusted)
        let reopened = makeSession(binding: WorkspaceTrustBinding(store: failingStore, workspaceID: id))
        await reopened.loadTrust()
        #expect(reopened.trust == .undetermined)
    }

    /// 取り消すと制限モードになり、記録が消える（次に開くときは未確認。設計 2.2）。
    @Test func revokingTrustRestrictsAndRemovesRecord() async throws {
        let session = makeSession()
        try await session.decideTrust(.trusted)

        try await session.revokeTrust()

        #expect(session.trust == .restricted)
        #expect(!session.isTrusted)
        #expect(await store.decision(for: id) == nil)
        let reopened = makeSession()
        await reopened.loadTrust()
        #expect(reopened.trust == .undetermined)
    }

    /// 取り消しの後に読み終えた記録で、状態を上書きしない。
    @Test func loadingAfterRevokeDoesNotOverrideIt() async throws {
        try await store.record(.trusted, for: id)
        let session = makeSession()
        try await session.revokeTrust()

        await session.loadTrust()
        #expect(session.trust == .restricted)
    }

    /// 記録を消せなくても、このセッションは制限モードにする。
    @Test func failureToRemoveRecordStillRestricts() async throws {
        let session = makeSession()
        try await session.decideTrust(.trusted)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storage.trustFileURL.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storage.trustFileURL.path(percentEncoded: false)) }

        await #expect(throws: WorkspaceError.self) {
            try await session.revokeTrust()
        }
        #expect(session.trust == .restricted)
    }

    /// 記録の読み書き先がなければ、記録を読まず、判定はメモリ上だけで変える。
    @Test func withoutBindingDecisionIsInMemoryOnly() async throws {
        try await store.record(.trusted, for: id)
        let session = makeSession(binding: nil)

        await session.loadTrust()
        #expect(session.trust == .undetermined)

        try await session.decideTrust(.trusted)
        #expect(session.isTrusted)
    }
}
