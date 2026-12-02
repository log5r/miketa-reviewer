import Foundation
import Testing
@testable import WorkspaceKit

/// 状態の保存先の配置と、版つきの JSON ファイルの読み書き（設計書 7.1、7.2）。
struct StateStorageTests {
    @Test func layoutUnderRoot() {
        let storage = StateStorage(rootURL: URL(filePath: "/tmp/State", directoryHint: .isDirectory))
        let id = WorkspaceID(normalizedPath: "/Users/example/Project")

        #expect(storage.trustFileURL.path(percentEncoded: false) == "/tmp/State/trust.json")
        #expect(storage.workspaceDirectoryURL(for: id).path(percentEncoded: false)
            == "/tmp/State/workspaces/15fe9b99d653417f54264809d3681d1cd1df1f1ca1bcaaab9c8dab2d8aea5200/")
    }
}

struct StateFileTests {
    private let directory: StateTestDirectory
    private let file: StateFile<WindowState>

    init() throws {
        directory = try StateTestDirectory()
        file = StateFile(url: directory.file("window-state.json"))
    }

    private static let sampleState = WindowState(layout: WindowLayout(
        selectedNavigator: "files",
        sidebar: PaneLayout(isCollapsed: false, width: 287.5),
        inspector: PaneLayout(isCollapsed: true, width: 270)
    ))

    /// 2026-12-03T01:02:03Z
    private static let sampleDate = Date(timeIntervalSince1970: 1_796_259_723)

    // MARK: - 往復

    @Test func windowStateRoundTrips() async throws {
        try await file.save(Self.sampleState)

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value == Self.sampleState)
    }

    @Test func defaultWindowStateRoundTrips() async throws {
        try await file.save(WindowState())
        let result = await file.load()
        #expect(result.outcome == .loaded)
        #expect(result.value == WindowState())
    }

    @Test func workspaceMetadataRoundTripsWithISO8601Dates() async throws {
        let metadataFile = StateFile<WorkspaceMetadata>(url: directory.file("workspace.json"))
        let metadata = WorkspaceMetadata(originalPath: "/Users/example/プロジェクト", createdAt: Self.sampleDate, lastOpenedAt: Self.sampleDate)

        try await metadataFile.save(metadata)
        let text = try #require(directory.read("workspace.json"))
        let result = await metadataFile.load()

        #expect(result.outcome == .loaded)
        #expect(result.value == metadata)
        #expect(text.contains(#""createdAt" : "2026-12-03T01:02:03Z""#))
        #expect(text.contains(#""originalPath" : "/Users/example/プロジェクト""#))
    }

    @Test func writtenFileHasFormatVersionAtTopLevelAndSortedKeys() async throws {
        try await file.save(Self.sampleState)
        let text = try #require(directory.read("window-state.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])

        #expect(object["formatVersion"] as? Int == WindowState.formatVersion)
        #expect(object["layout"] is [String: Any])
        // キーを辞書順に並べるので、出力は決まった形になる
        let formatVersion = try #require(text.range(of: "\"formatVersion\""))
        let layout = try #require(text.range(of: "\"layout\""))
        #expect(formatVersion.lowerBound < layout.lowerBound)
    }

    @Test func missingFileGivesDefault() async {
        let result = await file.load()
        #expect(result.outcome == .missing)
        #expect(result.value == WindowState())
    }

    // MARK: - 形式の発展

    /// 項目の欠落は既定値になり、知らない項目は無視する（T08、T11 が項目を足しても古いファイルを読める）。
    @Test func missingAndUnknownKeysAreTolerated() async throws {
        try directory.write(#"{"formatVersion": 1, "futureItem": {"a": 1}, "layout": {"sidebar": {"isCollapsed": true}}}"#, to: "window-state.json")

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value.layout == WindowLayout(sidebar: PaneLayout(isCollapsed: true, width: nil)))
    }

    /// 項目単位で読めない値は、その項目だけ既定値にする。ファイルは退避しない。
    @Test func unreadableItemFallsBackToDefault() async throws {
        try directory.write(#"{"formatVersion": 1, "layout": {"selectedNavigator": 3, "sidebar": {"isCollapsed": "no", "width": -5}}}"#, to: "window-state.json")

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value.layout == WindowLayout(selectedNavigator: nil, sidebar: PaneLayout(isCollapsed: false, width: nil)))
        #expect(directory.names() == ["window-state.json"])
    }

    @Test func olderVersionIsPassedToDecoder() async throws {
        // 版 1 のファイルを読むと、復号の userInfo に版が入る
        let probeFile = StateFile<VersionProbeState>(url: directory.file("probe.json"))
        try directory.write(#"{"formatVersion": 1}"#, to: "probe.json")
        let result = await probeFile.load()
        #expect(result.value.decodedFromVersion == 1)
    }

    // MARK: - ツリーの展開状態（T08）

    @Test func fileTreeStateRoundTrips() async throws {
        var state = Self.sampleState
        state.fileTree = FileTreeState(expandedPaths: [WorkspacePath("Sources")!, WorkspacePath("Sources/日本語")!])

        try await file.save(state)
        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value == state)
    }

    /// 展開状態は辞書順の相対パスの配列で書く（同じ状態から同じファイルができる）。
    @Test func expandedPathsAreWrittenSorted() async throws {
        let state = WindowState(layout: WindowLayout(), fileTree: FileTreeState(expandedPaths: [
            WorkspacePath("b")!, WorkspacePath("a/c")!, WorkspacePath("a")!,
        ]))

        try await file.save(state)
        let text = try #require(directory.read("window-state.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let fileTree = try #require(object["fileTree"] as? [String: Any])

        #expect(fileTree["expandedPaths"] as? [String] == ["a", "a/c", "b"])
    }

    /// T03 までのファイル（`fileTree` がない）は、レイアウトを保ったまま展開なしで読める。
    @Test func fileWithoutFileTreeStateOpensWithNothingExpanded() async throws {
        try directory.write(#"{"formatVersion": 1, "layout": {"selectedNavigator": "files"}}"#, to: "window-state.json")

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value.layout.selectedNavigator == "files")
        #expect(result.value.fileTree == FileTreeState())
    }

    /// 不正な相対パス、ルート、文字列でない要素は、その要素だけを捨てる。ファイルは退避しない。
    @Test func invalidExpandedPathsAreDropped() async throws {
        try directory.write(
            #"{"formatVersion": 1, "fileTree": {"expandedPaths": ["Sources", "../outside", "/absolute", "", "a//b", 3, null, "Sources/Core"]}}"#,
            to: "window-state.json"
        )

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value.fileTree.expandedPaths == [WorkspacePath("Sources")!, WorkspacePath("Sources/Core")!])
        #expect(directory.names() == ["window-state.json"])
    }

    /// 配列でない値は空として読む。ほかの項目は残る。
    @Test func expandedPathsThatAreNotAnArrayBecomeEmpty() async throws {
        try directory.write(
            #"{"formatVersion": 1, "layout": {"selectedNavigator": "files"}, "fileTree": {"expandedPaths": "Sources"}}"#,
            to: "window-state.json"
        )

        let result = await file.load()

        #expect(result.value.fileTree == FileTreeState())
        #expect(result.value.layout.selectedNavigator == "files")
    }

    // MARK: - 開いているタブ（T11）

    @Test func openDocumentsStateRoundTrips() async throws {
        var state = Self.sampleState
        state.openDocuments = OpenDocumentsState(
            tabs: [
                OpenDocumentTabState(
                    path: WorkspacePath("Sources/a.swift")!,
                    viewState: TextViewState(selection: 4821..<4830, firstVisibleLine: 120)
                ),
                OpenDocumentTabState(path: WorkspacePath("日本語/b.txt")!, isPreview: true),
            ],
            selectedPath: WorkspacePath("日本語/b.txt")!
        )

        try await file.save(state)
        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value == state)
    }

    @Test func openDocumentsAreWrittenInTheDesignedShape() async throws {
        let state = WindowState(layout: WindowLayout(), openDocuments: OpenDocumentsState(
            tabs: [OpenDocumentTabState(path: WorkspacePath("a.swift")!, viewState: TextViewState(selection: 3..<5, firstVisibleLine: 1))],
            selectedPath: WorkspacePath("a.swift")!
        ))

        try await file.save(state)
        let text = try #require(directory.read("window-state.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let openDocuments = try #require(object["openDocuments"] as? [String: Any])
        let tabs = try #require(openDocuments["tabs"] as? [[String: Any]])
        let viewState = try #require(tabs.first?["viewState"] as? [String: Any])

        #expect(openDocuments["selectedPath"] as? String == "a.swift")
        #expect(tabs.first?["path"] as? String == "a.swift")
        #expect(tabs.first?["isPreview"] as? Bool == false)
        #expect(viewState["firstVisibleLine"] as? Int == 1)
        #expect(viewState["selection"] as? [String: Int] == ["location": 3, "length": 2])
    }

    /// T08 までのファイル（`openDocuments` がない）は、ほかの項目を保ったままタブなしで読める。
    @Test func fileWithoutOpenDocumentsOpensWithNoTabs() async throws {
        try directory.write(#"{"formatVersion": 1, "fileTree": {"expandedPaths": ["Sources"]}}"#, to: "window-state.json")

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value.openDocuments == OpenDocumentsState())
        #expect(result.value.fileTree.expandedPaths == [WorkspacePath("Sources")!])
    }

    /// 不正なタブはそのタブだけを捨て、同じパスの 2 つ目以降も捨てる。プレビューは最初の 1 つだけ。
    /// 位置の負の値は 0 にする。どのタブにもない選択は nil。ファイルは退避しない。
    @Test func invalidTabsAreDroppedAndPreviewIsUnique() async throws {
        try directory.write(#"""
        {"formatVersion": 1, "openDocuments": {"selectedPath": "gone.txt", "tabs": [
          {"path": "a.txt", "isPreview": true, "viewState": {"selection": {"location": -3, "length": 2}, "firstVisibleLine": -1}},
          {"path": "../outside"}, {"path": ""}, {"isPreview": true}, 3, "b.txt",
          {"path": "a.txt"},
          {"path": "b.txt", "isPreview": true, "viewState": "broken"},
          {"path": "c.txt", "isPreview": "yes"}
        ]}}
        """#, to: "window-state.json")

        let result = await file.load()

        #expect(result.outcome == .loaded)
        #expect(result.value.openDocuments == OpenDocumentsState(tabs: [
            OpenDocumentTabState(path: WorkspacePath("a.txt")!, isPreview: true, viewState: TextViewState(selection: 0..<2, firstVisibleLine: 0)),
            OpenDocumentTabState(path: WorkspacePath("b.txt")!),
            OpenDocumentTabState(path: WorkspacePath("c.txt")!),
        ]))
        #expect(directory.names() == ["window-state.json"])
    }

    // MARK: - 退避

    @Test func futureVersionIsMovedAsideAndDefaultIsUsed() async throws {
        let original = #"{"formatVersion": 99, "layout": {}}"#
        try directory.write(original, to: "window-state.json")

        let result = file.loadSynchronously(now: Self.sampleDate)

        let quarantined = directory.file("window-state.unreadable-20261203T010203Z.json")
        #expect(result.outcome == .quarantined(quarantined))
        #expect(result.value == WindowState())
        #expect(directory.names() == ["window-state.unreadable-20261203T010203Z.json"])
        #expect(directory.read("window-state.unreadable-20261203T010203Z.json") == original)
    }

    @Test(arguments: [
        "{not json",
        "",
        "[1, 2]",
        #"{"layout": {}}"#,                       // formatVersion がない
        #"{"formatVersion": "1"}"#,               // 版が数でない
        #"{"formatVersion": 0}"#,
    ])
    func malformedFileIsMovedAside(contents: String) async throws {
        try directory.write(contents, to: "window-state.json")

        let result = file.loadSynchronously(now: Self.sampleDate)

        guard case .quarantined = result.outcome else {
            Issue.record("退避されなかった: \(result.outcome)")
            return
        }
        #expect(result.value == WindowState())
        #expect(directory.names() == ["window-state.unreadable-20261203T010203Z.json"])
    }

    @Test func valueThatCannotBeDecodedIsMovedAside() async throws {
        // 最上位がキー付きでない値は、項目単位の既定値で救えない
        let strictFile = StateFile<StrictState>(url: directory.file("strict.json"))
        try directory.write(#"{"formatVersion": 1, "required": "text"}"#, to: "strict.json")

        let result = strictFile.loadSynchronously(now: Self.sampleDate)

        #expect(result.outcome == .quarantined(directory.file("strict.unreadable-20261203T010203Z.json")))
        #expect(result.value == StrictState())
    }

    @Test func quarantineNamesDoNotCollideWithinTheSameSecond() async throws {
        for _ in 0..<2 {
            try directory.write("{broken", to: "window-state.json")
            _ = file.loadSynchronously(now: Self.sampleDate)
        }
        #expect(directory.names() == [
            "window-state.unreadable-20261203T010203Z-2.json",
            "window-state.unreadable-20261203T010203Z.json",
        ])
    }

    /// 退避は名前ごとに新しい 3 つだけを残す。ほかの名前の退避には触れない。
    @Test func onlyNewestQuarantinedFilesAreKept() async throws {
        try directory.write("{}", to: "workspace.unreadable-20200101T000000Z.json")
        for second in 0..<5 {
            try directory.write("{broken \(second)", to: "window-state.json")
            _ = file.loadSynchronously(now: Self.sampleDate.addingTimeInterval(Double(second)))
        }

        #expect(directory.names() == [
            "window-state.unreadable-20261203T010205Z.json",
            "window-state.unreadable-20261203T010206Z.json",
            "window-state.unreadable-20261203T010207Z.json",
            "workspace.unreadable-20200101T000000Z.json",
        ])
        #expect(directory.read("window-state.unreadable-20261203T010207Z.json") == "{broken 4")
    }

    @Test func savingAfterQuarantineWritesFreshFile() async throws {
        try directory.write("{broken", to: "window-state.json")
        _ = await file.load()

        try await file.save(Self.sampleState)

        #expect(await file.load().value == Self.sampleState)
    }

    // MARK: - アトミックな書き込み

    /// 一時ファイルを書いた後、置き換える前に失敗しても、元のファイルが残り、一時ファイルは消える。
    @Test func failureBeforeReplacingKeepsOriginalFile() async throws {
        try await file.save(Self.sampleState)
        let original = try #require(directory.read("window-state.json"))
        struct InjectedFailure: Error {}
        var temporaryFile: URL?

        #expect(throws: WorkspaceError.self) {
            try file.saveSynchronously(WindowState()) { temporary in
                temporaryFile = temporary
                // 一時ファイルには新しい内容が書かれている
                #expect(FileManager.default.contents(atPath: temporary.path(percentEncoded: false)) == (try? StateFile<WindowState>.encode(WindowState())))
                throw InjectedFailure()
            }
        }

        #expect(directory.read("window-state.json") == original)
        #expect(directory.names() == ["window-state.json"])
        let temporary = try #require(temporaryFile)
        #expect(temporary.deletingLastPathComponent().standardizedFileURL == directory.url.standardizedFileURL)
        #expect(temporary.lastPathComponent.hasPrefix(".window-state.json."))
        #expect(await file.load().value == Self.sampleState)
    }

    /// 一時ファイルを作れない（書き込みの権限がない）ときも、元のファイルが残る。
    @Test func unwritableDirectoryKeepsOriginalFile() async throws {
        try await file.save(Self.sampleState)
        let original = try #require(directory.read("window-state.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.url.path(percentEncoded: false))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.url.path(percentEncoded: false))
        }

        await #expect(throws: WorkspaceError.stateFileFailed(errno: EACCES)) {
            try await file.save(WindowState())
        }

        #expect(directory.read("window-state.json") == original)
        #expect(directory.names() == ["window-state.json"])
    }

    @Test func createsMissingDirectories() async throws {
        let nested = StateFile<WindowState>(url: directory.url.appending(path: "workspaces/abc/window-state.json"))
        try await nested.save(Self.sampleState)
        #expect(await nested.load().value == Self.sampleState)
    }

    @Test func leftoverTemporaryFilesAreRemovedOnLoad() async throws {
        try await file.save(Self.sampleState)
        try directory.write("partial", to: ".window-state.json.0123-ABCD.tmp")
        try directory.write("other", to: ".workspace.json.0123-ABCD.tmp")

        let result = await file.load()

        #expect(result.value == Self.sampleState)
        #expect(directory.names() == [".workspace.json.0123-ABCD.tmp", "window-state.json"])
    }

    @Test func timestampIsUTC() {
        #expect(StateFile<WindowState>.timestamp(Self.sampleDate) == "20261203T010203Z")
    }
}

/// 復号のときに渡された版を記録する
private struct VersionProbeState: PersistedState {
    static var formatVersion: Int { 2 }
    var decodedFromVersion: Int?

    init() {}

    init(from decoder: any Decoder) throws {
        decodedFromVersion = decoder.userInfo[.persistedStateFormatVersion] as? Int
    }

    func encode(to encoder: any Encoder) throws {}
}

/// 項目単位の既定値を持たない（読めなければ全体が読めない）
private struct StrictState: PersistedState {
    static var formatVersion: Int { 1 }
    var required: Int = 0
}
