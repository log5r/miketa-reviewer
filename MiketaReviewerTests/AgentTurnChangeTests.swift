import AgentKit
import AppKit
import DiffCore
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ターンの要約の行とターンの差分のタブ（設計書 2.3、2.5 の「ターンの差分のタブ」。AG-13、DF-19、RV-01、計画 3 の M12。T70）
@MainActor
final class AgentTurnChangeTests {
    typealias ChangedFile = TurnSummaryRecord.ChangedFile
    typealias Ref = TurnSummaryRecord.SnapshotReference

    /// ターンの差分の読み取り口の代わり。git を使わない
    final class FakeReader: TurnChangeReading {
        var sessionFiles: [ChangedFile] = []
        var sessionFailure: (any Error)?
        var existing: Set<String>? = []
        private(set) var sessionRequests: [(Ref, Ref)] = []

        func readTurnChange(_ target: TurnChangeTarget) async throws -> TurnChangeComputer.Input {
            TurnChangeComputer.Input(old: Data("one\n".utf8), new: Data("two\n".utf8))
        }

        func turnChanges(from start: Ref, to end: Ref) async throws -> [ChangedFile] {
            sessionRequests.append((start, end))
            if let sessionFailure { throw sessionFailure }
            return sessionFiles
        }

        func existingSnapshots(_ refNames: Set<String>) async -> Set<String>? {
            existing.map { $0.intersection(refNames) }
        }

        func turnChangeLocation(for target: TurnChangeTarget) -> DiffTabLocation? {
            WorkspacePath(target.file.path).map(DiffTabLocation.workspace)
        }

        func reviewBasis(for target: TurnChangeTarget, turn: TurnChangeComputer.Input) async throws -> DiffEditBasis? {
            nil
        }
    }

    static let firstStart = Ref(refName: "refs/miketa/wt/s1/000001-turn-start", commit: String(repeating: "a", count: 40))
    static let firstEnd = Ref(refName: "refs/miketa/wt/s1/000002-turn-end", commit: String(repeating: "b", count: 40))
    static let secondStart = Ref(refName: "refs/miketa/wt/s1/000003-turn-start", commit: String(repeating: "c", count: 40))
    static let secondEnd = Ref(refName: "refs/miketa/wt/s1/000004-turn-end", commit: String(repeating: "d", count: 40))
    static let files = [
        ChangedFile(kind: .modified, path: "Sources/a.swift"),
        ChangedFile(kind: .added, path: "Sources/b.swift"),
        ChangedFile(kind: .renamed, path: "Sources/new.swift", oldPath: "Sources/old.swift"),
    ]
    static let reference = AgentSessionReference(provider: .claudeCode, id: "session-1")

    static func summary(
        _ turn: TurnID = "turn-1",
        files: [ChangedFile] = files,
        start: Ref? = firstStart,
        end: Ref? = firstEnd,
        headChanged: Bool = false,
        excluded: [String] = []
    ) -> TurnSummaryRecord {
        TurnSummaryRecord(
            turn: turn, stopReason: .endTurn, start: start, end: end, comparison: .compared(files),
            headChanged: headChanged, excluded: excluded
        )
    }

    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []
    private let reader = FakeReader()

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "AgentTurnChangeTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory.appending(path: "Sources"), withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: temporaryDirectory.appending(path: "Sources/a.swift"))
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func closeAll() {
        for controller in controllers {
            controller.close()
            controller.session.close()
        }
        controllers.removeAll()
    }

    // MARK: - 行

    /// リンクの範囲と、その値（ターンとファイルの番号）
    private static func links(in text: NSAttributedString) -> [(text: String, link: (turn: TurnID, fileIndex: Int))] {
        var result: [(String, (TurnID, Int))] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value, let link = ChatRowPresentation.turnFile(forLink: value) else { return }
            result.append(((text.string as NSString).substring(with: range), (link.turn, link.fileIndex)))
        }
        return result.map { (text: $0.0, link: (turn: $0.1.0, fileIndex: $0.1.1)) }
    }

    /// ファイルごとに状態の語とパスを並べ、パスはそのターンのファイルのリンクにする。名前変更は「元 → 先」
    @Test func summaryListsChangedFilesAsLinks() {
        let content = ChatRowPresentation.content(for: .turnSummary(Self.summary()))
        let lines = content.text.string.components(separatedBy: "\n")
        #expect(lines == [
            AgentStrings.turnChangedFiles(3),
            AgentStrings.turnFileKind(.modified) + "  Sources/a.swift",
            AgentStrings.turnFileKind(.added) + "  Sources/b.swift",
            AgentStrings.turnFileKind(.renamed) + "  Sources/old.swift → Sources/new.swift",
        ])
        let links = Self.links(in: content.text)
        #expect(links.map(\.text) == ["Sources/a.swift", "Sources/b.swift", "Sources/old.swift → Sources/new.swift"])
        #expect(links.map(\.link.turn) == ["turn-1", "turn-1", "turn-1"])
        #expect(links.map(\.link.fileIndex) == [0, 1, 2])
        #expect(content.disclosure == nil)
        #expect(content.showsSessionChanges)
        #expect(content.hasButtons)
    }

    /// 11 個以上は最初の 10 個と「ほか n 個」。折りたたみを開くと全部
    @Test func manyFilesAreCollapsed() {
        let many = (1...12).map { ChangedFile(kind: .modified, path: "f\($0).txt") }
        let collapsed = ChatRowPresentation.content(for: .turnSummary(Self.summary(files: many)))
        #expect(Self.links(in: collapsed.text).count == 10)
        #expect(collapsed.text.string.components(separatedBy: "\n").last == AgentStrings.turnMoreFiles(2))
        #expect(collapsed.disclosure == .collapsed)

        let expanded = ChatRowPresentation.content(for: .turnSummary(Self.summary(files: many)), isExpanded: true)
        #expect(Self.links(in: expanded.text).map(\.link.fileIndex) == Array(0..<12))
        #expect(!expanded.text.string.contains(AgentStrings.turnMoreFiles(2)))
        #expect(expanded.disclosure == .expanded)
    }

    /// 変更がなければその旨。HEAD の変化と除いたファイル（3 個まで、ほかは件数）を添える
    @Test func summaryNotesHeadChangesAndExcludedFiles() {
        let excluded = ["big.bin", "huge.bin", "large.bin", "more.bin", "rest.bin"]
        let content = ChatRowPresentation.content(for: .turnSummary(Self.summary(files: [], headChanged: true, excluded: excluded)))
        let names = ListFormatter.localizedString(byJoining: ["big.bin", "huge.bin", "large.bin"])
        #expect(content.text.string.components(separatedBy: "\n") == [
            AgentStrings.turnNoChanges,
            AgentStrings.turnHeadChanged,
            AgentStrings.turnExcludedFiles(names, more: 2),
        ])
        #expect(Self.links(in: content.text).isEmpty)
        #expect(ChatRowPresentation.excludedText(["one.bin"]) == AgentStrings.turnExcludedFiles("one.bin", more: 0))
        #expect(!AgentStrings.turnExcludedFiles("one.bin", more: 0).contains("0"))
    }

    /// 記録しなかった・比べられなかったときは 1 行の文だけ。両端がなければ「このセッション全体の変更を表示」は出さない
    @Test func unrecordedTurnsShowOneLine() {
        let unrecorded = TurnSummaryRecord(
            turn: "turn-1", stopReason: .endTurn, start: nil, end: nil, comparison: .notRecorded, headChanged: false, excluded: []
        )
        let content = ChatRowPresentation.content(for: .turnSummary(unrecorded))
        #expect(content.text.string == AgentStrings.turnNotRecorded)
        #expect(!content.showsSessionChanges)
        #expect(!content.hasButtons)

        let failed = TurnSummaryRecord(
            turn: "turn-1", stopReason: .endTurn, start: Self.firstStart, end: nil, comparison: .failed("x"), headChanged: false, excluded: []
        )
        #expect(ChatRowPresentation.content(for: .turnSummary(failed)).text.string == AgentStrings.turnComparisonFailed)
        #expect(!ChatRowPresentation.content(for: .turnSummary(failed)).showsSessionChanges)
    }

    /// ターンのファイルのリンクは往復する。ほかのリンクは扱わない
    @Test func turnFileLinksRoundTrip() throws {
        let link = try #require(ChatRowPresentation.turnFileLink(turn: "turn/1 ?&x", fileIndex: 3))
        let parsed = try #require(ChatRowPresentation.turnFile(forLink: link))
        #expect(parsed.turn == "turn/1 ?&x")
        #expect(parsed.fileIndex == 3)
        #expect(ChatRowPresentation.turnFile(forLink: link.absoluteString)?.fileIndex == 3)
        #expect(ChatRowPresentation.turnFile(forLink: URL(string: "https://example.com/1?turn=t")!) == nil)
        #expect(ChatRowPresentation.turnFile(forLink: "miketa-turn-file:x?turn=t") == nil)
        #expect(ChatRowPresentation.turnFile(forLink: "miketa-turn-file:1") == nil)
    }

    /// セルは「このセッション全体の変更を表示」を出し、押すと知らせる
    @Test func cellShowsTheSessionChangesButton() throws {
        let cell = ChatRowCellView()
        var pressed = 0
        cell.onShowSessionChanges = { pressed += 1 }
        cell.configure(ChatRowPresentation.content(for: .turnSummary(Self.summary())))
        let button = try #require(cell.sessionChangesButton)
        #expect(button.title == AgentStrings.showSessionChanges)
        #expect(button.accessibilityIdentifier() == ChatRowCellView.sessionChangesAccessibilityIdentifier)
        #expect(cell.choiceButtons.isEmpty)
        button.performClick(nil)
        #expect(pressed == 1)

        cell.configure(ChatRowPresentation.content(for: .turnSummary(Self.summary(start: nil))))
        #expect(cell.sessionChangesButton == nil)
    }

    // MARK: - ウィンドウ

    /// 2 つのターンの要約を記録した会話と、`windowState` を保存してから、ウィンドウを開いて復元する
    private func restoredController(
        _ summaries: [TurnSummaryRecord] = [
            summary("turn-1"),
            summary("turn-2", files: [files[0]], start: secondStart, end: secondEnd),
        ],
        windowState: (inout WindowState) -> Void = { _ in }
    ) async throws -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: temporaryDirectory)
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        let seed = WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID)
        await seed.load()
        seed.update { state in
            state.agent = AgentAreaState(session: Self.reference)
            windowState(&state)
        }
        await seed.flush()
        let store = AgentSessionStore(directoryURL: seed.directoryURL)
        let recorder = try #require(store.recorder(for: Self.reference))
        for summary in summaries {
            recorder.append(TranscriptRecord(date: .now, entry: .turnStarted(summary.turn, prompt: [.text("直して")])))
            recorder.append(TranscriptRecord(date: .now, entry: .turnEnded(summary.turn, .endTurn)))
            recorder.append(TranscriptRecord(date: .now, entry: .turnSummary(summary)))
        }
        await recorder.flush()

        let session = WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url))
        session.documents.turnChangeReader = reader
        let controller = WorkspaceWindowController(
            session: session, folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            agentHosting: AgentTestSupport.FakeHosting(provider: AgentTestSupport.FakeProvider())
        )
        controllers.append(controller)
        await controller.prepare()
        // ウィンドウの管理と同じく、準備の後に始める。git を使えないホストなので、リポジトリの状態はすぐ定まる
        session.start()
        await AgentTestSupport.settle()
        return controller
    }

    /// 要約のファイルのリンクは、そのターンでの変更をプレビューで開く。次・前のファイルはそのターンの並びでたどる（DF-06）
    @Test func linksOpenTheTurnChangeAndNavigateItsFiles() async throws {
        defer { closeAll() }
        let controller = try await restoredController()
        let panel = controller.agentPanel
        #expect(panel.model.turnSummaries.map(\.turn) == ["turn-1", "turn-2"])

        let link = try #require(ChatRowPresentation.turnFileLink(turn: "turn-1", fileIndex: 1))
        #expect(panel.openLink(link))
        let documents = controller.session.documents
        let opened = try #require(documents.selected)
        #expect(opened.kind == .turnChange)
        #expect(opened.isPreview)
        #expect(opened.turnChange == TurnChangeTarget.turn(Self.summary("turn-1"), file: Self.files[1]))
        #expect(opened.path == WorkspacePath("Sources/b.swift"))
        controller.editorTabs.applyModelChanges()
        let tab = try #require(controller.editorTabs.selectedDiffTabViewController)
        #expect(tab.turnChangeTitleField.stringValue == DiffTabPresentation.turnChangeTitle(.turn("turn-1")))

        // 範囲の外の番号と、ない要約のリンクは何も開かない（リンクとしては扱う）
        #expect(panel.openLink(try #require(ChatRowPresentation.turnFileLink(turn: "turn-1", fileIndex: 9))))
        #expect(panel.openLink(try #require(ChatRowPresentation.turnFileLink(turn: "turn-9", fileIndex: 0))))
        #expect(documents.selected === opened)

        // 次・前のファイル（DF-06）。プレビューを置き換え、端では止まる
        #expect(controller.canMoveToChangedFile(.previous))
        #expect(controller.canMoveToChangedFile(.next))
        controller.moveToChangedFile(.next, landing: .first)
        #expect(documents.selected?.turnChange?.file == Self.files[2])
        #expect(documents.documents.filter { $0.kind == .turnChange }.count == 1)
        #expect(!controller.canMoveToChangedFile(.next))
        controller.moveToChangedFile(.previous, landing: .first)
        controller.moveToChangedFile(.previous, landing: .first)
        #expect(documents.selected?.turnChange?.file == Self.files[0])
        #expect(!controller.canMoveToChangedFile(.previous))
    }

    /// 「このセッション全体の変更を表示」は、最初のターンの開始時と最後のターンの終了時を比べ、最初のファイルを開く
    @Test func sessionChangesOpenTheFirstFile() async throws {
        defer { closeAll() }
        let controller = try await restoredController()
        let panel = controller.agentPanel
        reader.sessionFiles = [Self.files[1], Self.files[0]]
        panel.showSessionChanges()
        await panel.sessionChangesTask?.value
        #expect(reader.sessionRequests.map(\.0) == [Self.firstStart])
        #expect(reader.sessionRequests.map(\.1) == [Self.secondEnd])
        let opened = try #require(controller.session.documents.selected?.turnChange)
        #expect(opened.scope == .session)
        #expect(opened.files == [Self.files[1], Self.files[0]])
        #expect(opened.file == Self.files[1])
        #expect(panel.model.failure == nil)
    }

    /// セッション全体で変更がない、比べられないときは、パネルの知らせにして開かない
    @Test func sessionChangesReportNothingToShow() async throws {
        defer { closeAll() }
        let controller = try await restoredController()
        let panel = controller.agentPanel
        panel.showSessionChanges()
        await panel.sessionChangesTask?.value
        #expect(panel.model.failure == AgentStrings.noSessionChanges)
        #expect(controller.session.documents.selected == nil)

        reader.sessionFailure = RepositoryError.notAvailable
        panel.showSessionChanges()
        await panel.sessionChangesTask?.value
        #expect(panel.model.failure == AgentStrings.sessionChangesFailed)
        #expect(controller.session.documents.selected == nil)
    }

    /// 保存したターンの差分のタブは、リポジトリの状態が定まってから、参照があるものだけ戻す（M12）
    @Test func savedTurnTabsAreRestoredWhenTheirSnapshotsExist() async throws {
        defer { closeAll() }
        let kept = TurnChangeTarget.turn(Self.summary("turn-1"), file: Self.files[0])!
        let gone = TurnChangeTarget.turn(Self.summary("turn-2", start: Self.secondStart, end: Self.secondEnd), file: Self.files[1])!
        reader.existing = [Self.firstStart.refName, Self.firstEnd.refName]
        let controller = try await restoredController { state in
            state.openDocuments.turnChanges = [
                TurnChangeTabState(index: 0, isPreview: false, isSelected: true, target: kept, repositoryPath: nil, path: WorkspacePath("Sources/a.swift")),
                TurnChangeTabState(index: 1, isPreview: false, isSelected: false, target: gone, repositoryPath: nil, path: WorkspacePath("Sources/b.swift")),
            ]
        }
        await controller.turnChangeRestoration?.value
        let documents = controller.session.documents
        #expect(documents.documents.compactMap(\.turnChange) == [kept])
        #expect(documents.selected?.turnChange == kept)
        #expect(!documents.hasPendingTurnChanges)
        #expect(documents.state.turnChanges.map(\.target) == [kept])
    }
}
