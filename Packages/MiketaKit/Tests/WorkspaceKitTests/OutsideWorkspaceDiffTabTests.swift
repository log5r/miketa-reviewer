import DiffCore
import Foundation
import GitKit
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

private let readme = DiffTabLocation.outsideWorkspace(RepoPath("README.md"))

// MARK: - タブの一覧と保存

/// ワークスペースの外の差分のタブの開き方と保存（T55。設計 2.5 の「ワークスペースの外の差分のタブ」。仕様 DF-13、WS-05）
@MainActor
struct OutsideWorkspaceDiffTabListTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    /// 計算を記録するだけの受け手
    private final class RecordingLoader: DiffLoading {
        var loads: [DiffTabLocation?] = []

        func loadDiff(of document: OpenDocument) {
            loads.append(document.diffLocation)
        }

        func cancelDiff(of document: OpenDocument) {}
    }

    private func makeDocuments(_ loader: RecordingLoader) -> OpenDocuments {
        contents.setFile("README.md", "inside\n")
        contents.setFile("a.txt", "a\n")
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        documents.diffLoader = loader
        return documents
    }

    /// 外の変更はリポジトリのパスで開き、同じパスでは同じタブを選ぶ。同じ相対パスの中のタブやエディタのタブとは別
    @Test func outsideChangeOpensItsOwnTab() {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let editor = documents.open(path("README.md"), presentation: .pinned)
        let inside = documents.openDiff(path("README.md"), comparison: .workingTreeToIndex, presentation: .pinned)

        let outside = documents.openDiff(readme, comparison: .workingTreeToIndex, presentation: .preview)

        #expect(outside !== inside && outside !== editor)
        #expect(outside.kind == .diff)
        #expect(outside.outsideWorkspacePath == RepoPath("README.md"))
        #expect(outside.diffLocation == readme)
        #expect(outside.name == "README.md")
        #expect(outside.displayPath == "README.md")
        #expect(inside.diffLocation == .workspace(path("README.md")))
        #expect(documents.selected === outside)
        #expect(documents.diffDocument(at: readme) === outside)
        #expect(documents.diffDocument(at: path("README.md")) === inside)
        // ワークスペースのパスで文書を探す処理には結び付かない
        #expect(documents.document(at: outside.path) == nil)

        // 同じパスを開き直すとそのタブを選び、比較対象を変える。固定の要求で固定にする
        documents.select(editor)
        let again = documents.openDiff(readme, comparison: .indexToHead, presentation: .pinned)
        #expect(again === outside)
        #expect(documents.selected === outside)
        #expect(outside.diff?.comparison == .indexToHead)
        #expect(!outside.isPreview)
        #expect(documents.documents.count == 3)
    }

    /// 名前は最後の要素、表示するパスはリポジトリのパス
    @Test func nestedOutsidePathShowsTheRepositoryPath() {
        let documents = makeDocuments(RecordingLoader())
        let document = documents.openDiff(.outsideWorkspace(RepoPath("docs/guide/intro.md")), comparison: .workingTreeToIndex, presentation: .preview)
        #expect(document.name == "intro.md")
        #expect(document.displayPath == "docs/guide/intro.md")
    }

    /// 中と外の差分のタブを保存して戻す。外のタブはリポジトリのパスで書き、選択中ならその旨を書く
    @Test func stateRoundTripsOutsideTabs() async throws {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        documents.open(path("a.txt"), presentation: .pinned)
        documents.openDiff(path("a.txt"), comparison: .indexToHead, presentation: .pinned)
        documents.openDiff(.outsideWorkspace(RepoPath("docs/x.md")), comparison: .workingTreeToHead, presentation: .pinned)
        documents.openDiff(readme, comparison: .workingTreeToIndex, presentation: .preview)

        let data = try JSONEncoder().encode(documents.state)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tabs = try #require(json["tabs"] as? [[String: Any]])
        #expect(tabs[2]["repositoryPath"] as? String == "docs/x.md")
        #expect(tabs[2]["path"] == nil)
        #expect(tabs[1]["repositoryPath"] == nil)
        #expect(json["selectedRepositoryPath"] as? String == "README.md")
        #expect(json["selectedPath"] == nil)

        let state = try JSONDecoder().decode(OpenDocumentsState.self, from: data)
        #expect(state == documents.state)
        #expect(state.selectedIndex == 3)

        let restored = OpenDocuments(content: contents, makeTextDocument: factory.make)
        let restoredLoader = RecordingLoader()
        restored.diffLoader = restoredLoader
        await restored.restore(state)

        #expect(restored.documents.map(\.kind) == [.file, .diff, .diff, .diff])
        #expect(restored.documents.map(\.diffLocation) == [
            nil, .workspace(path("a.txt")), .outsideWorkspace(RepoPath("docs/x.md")), readme,
        ])
        #expect(restored.documents.map { $0.diff?.comparison } == [nil, .indexToHead, .workingTreeToHead, .workingTreeToIndex])
        #expect(restored.selected === restored.diffDocument(at: readme))
        #expect(restored.selected?.isPreview == true)
        #expect(restoredLoader.loads == [readme])
    }

    /// T43 の形式（`path` と `diff`）はそのまま読める。外のタブは、パスが不正か比較対象がなければ捨てる
    @Test func readsTheT43FormatAndDropsInvalidOutsideTabs() throws {
        let json = """
        {"tabs": [
            {"path": "a.txt"},
            {"path": "a.txt", "diff": "workingTreeToIndex"},
            {"repositoryPath": "README.md", "diff": "indexToHead"},
            {"repositoryPath": "../escape.txt", "diff": "indexToHead"},
            {"repositoryPath": "/abs.txt", "diff": "indexToHead"},
            {"repositoryPath": "", "diff": "indexToHead"},
            {"repositoryPath": "no-diff.txt"},
            {"repositoryPath": "README.md", "diff": "workingTreeToHead"}
        ], "selectedRepositoryPath": "README.md", "selectedIsDiff": true}
        """
        let state = try JSONDecoder().decode(OpenDocumentsState.self, from: Data(json.utf8))
        #expect(state.tabs == [
            OpenDocumentTabState(path: path("a.txt")),
            OpenDocumentTabState(path: path("a.txt"), diff: .workingTreeToIndex),
            OpenDocumentTabState(repositoryPath: RepoPath("README.md"), diff: .indexToHead),
        ])
        #expect(state.selectedRepositoryPath == RepoPath("README.md"))
        #expect(state.selectedPath == nil)
        #expect(state.selectedIsDiff)
        #expect(state.selectedIndex == 2)

        let t43 = """
        {"tabs": [{"path": "a.txt"}, {"path": "b.txt", "diff": "indexToHead"}], "selectedPath": "b.txt", "selectedIsDiff": true}
        """
        let old = try JSONDecoder().decode(OpenDocumentsState.self, from: Data(t43.utf8))
        #expect(old.tabs.map(\.diffLocation) == [nil, .workspace(path("b.txt"))])
        #expect(old.selectedIndex == 1)
        #expect(old.selectedRepositoryPath == nil)
    }

    /// 選択中の外のタブが一覧になければ、選択はない
    @Test func outsideSelectionMustExist() {
        let state = OpenDocumentsState(
            tabs: [OpenDocumentTabState(path: path("a.txt"), diff: .indexToHead)],
            selectedPath: path("a.txt"), selectedIsDiff: true, selectedRepositoryPath: RepoPath("README.md")
        )
        #expect(state.selectedRepositoryPath == nil)
        #expect(state.selectedPath == nil)
        #expect(state.selectedIndex == nil)
    }

    /// 名前変更・移動では外のタブを付け替えない（ワークスペースのパスを持たない）
    @Test func relocationLeavesOutsideTabs() {
        let loader = RecordingLoader()
        let documents = makeDocuments(loader)
        let outside = documents.openDiff(readme, comparison: .workingTreeToIndex, presentation: .pinned)
        loader.loads = []

        let moved = documents.relocate(for: PathMove(source: path("README.md"), destination: path("NOTES.md")))

        #expect(moved.isEmpty)
        #expect(outside.path == .root)
        #expect(outside.diffLocation == readme)
        #expect(loader.loads.isEmpty)
    }
}

// MARK: - セッションでの計算

/// ワークスペースの外の差分の計算（T55。設計 2.5 の「ワークスペースの外の差分のタブ」）。ワークスペースは作業ツリーの `app`
@MainActor
struct OutsideWorkspaceDiffSessionTests {
    private let workTree = "/private/tmp/Repo"
    private let root = URL(filePath: "/private/tmp/Repo/app", directoryHint: .isDirectory)
    private let files = FakeFileContents()
    private let host: FakeWorkspaceHost
    private let clock = ManualClock()
    private var client: FakeGitClient { host.git.client }

    init() {
        host = FakeWorkspaceHost(fileContents: files)
    }

    private static let indexID = ObjectID(hex: String(repeating: "2", count: 40))!

    private func status(_ entries: [StatusEntry]) -> RepositoryStatus {
        RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil), entries: entries)
    }

    private func tracked(_ path: String, staged: ChangeKind? = nil, unstaged: ChangeKind? = .modified) -> StatusEntry {
        .tracked(TrackedChange(
            path: RepoPath(path), staged: staged, unstaged: unstaged,
            headMode: .regular, indexMode: .regular, worktreeMode: .regular,
            headID: ObjectID(hex: String(repeating: "1", count: 40))!, indexID: Self.indexID
        ))
    }

    private func startTrustedSession() async throws -> WorkspaceSession {
        host.git.setOutcome(.repository(FakeGit.location(workTree: workTree)))
        let session = WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
        session.start()
        try await session.decideTrust(.trusted)
        await waitUntil { if case .loaded = session.repository.state { true } else { false } }
        return session
    }

    private func close(_ session: WorkspaceSession) async {
        session.close()
        await session.waitUntilClosed()
    }

    /// 作業ツリーの側はホストでなくリポジトリの口で読む。選んだ変更の操作から破棄を除く
    @Test func workingTreeIsReadThroughTheRepository() async throws {
        client.setStatus(status([tracked("README.md")]))
        client.setBlob(.index, "README.md", "a\nb\n")
        client.setWorkingTreeFile("README.md", "a\nB\n")
        // 同じ相対パスのワークスペースの中のファイルは読まない
        files.setFile("README.md", "inside\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(readme, comparison: .workingTreeToIndex, presentation: .preview)
        await session.waitForPendingDiffs()

        let content = try #require(document.diff?.loadedContent)
        guard case .text(let diff) = content.body else {
            Issue.record("差分にならない: \(String(describing: document.diff?.content))")
            return
        }
        #expect(diff.oldLines == ["a", "b"])
        #expect(diff.newLines == ["a", "B"])
        #expect(client.blobReads.last == FakeBlobRead(source: .index, path: "README.md", form: .workingTree))
        #expect(client.workingTreeReads == ["README.md"])
        #expect(files.reads.isEmpty)
        #expect(content.editBasis?.path == RepoPath("README.md"))
        #expect(content.editBasis?.isOutsideWorkspace == true)
        #expect(content.editBasis?.operations == [.stage])
        await close(session)
    }

    /// インデックス対 HEAD は作業ツリーを読まない。アンステージは使える
    @Test func indexAgainstHeadDoesNotReadTheWorkingTree() async throws {
        client.setStatus(status([tracked("docs/x.md", staged: .modified, unstaged: nil)]))
        client.setBlob(.head, "docs/x.md", "old\n")
        client.setBlob(.index, "docs/x.md", "new\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(.outsideWorkspace(RepoPath("docs/x.md")), comparison: .indexToHead, presentation: .preview)
        await session.waitForPendingDiffs()

        let content = try #require(document.diff?.loadedContent)
        guard case .text(let diff) = content.body else {
            Issue.record("差分にならない: \(String(describing: document.diff?.content))")
            return
        }
        #expect(diff.oldLines == ["old"])
        #expect(diff.newLines == ["new"])
        #expect(client.workingTreeReads.isEmpty)
        #expect(content.editBasis?.operations == [.unstage])
        await close(session)
    }

    /// 作業ツリーにない（削除した）外のファイルは新側が空
    @Test func deletedOutsideFileHasAnEmptyNewSide() async throws {
        client.setStatus(status([tracked("gone.md", unstaged: .deleted)]))
        client.setBlob(.index, "gone.md", "a\n")
        let session = try await startTrustedSession()

        let document = session.documents.openDiff(.outsideWorkspace(RepoPath("gone.md")), comparison: .workingTreeToIndex, presentation: .preview)
        await session.waitForPendingDiffs()

        guard case .text(let diff) = document.diff?.loadedContent?.body else {
            Issue.record("差分にならない: \(String(describing: document.diff?.content))")
            return
        }
        #expect(diff.oldLines == ["a"])
        #expect(diff.newLines.isEmpty)
        await close(session)
    }
}

/// 外のファイルでは、選んだ変更の操作から破棄を除く（T55）
@Test func outsideEditBasisHasNoDiscard() {
    var basis = DiffEditBasis(
        path: RepoPath("README.md"), comparison: .workingTreeToIndex, indexID: nil, oldExists: true, newExists: true, isUntracked: false
    )
    #expect(basis.operations == [.stage, .discard])
    basis.isOutsideWorkspace = true
    #expect(basis.operations == [.stage])
    basis.comparison = .indexToHead
    #expect(basis.operations == [.unstage])
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
