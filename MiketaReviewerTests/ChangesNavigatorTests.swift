import AppKit
import Foundation
import GitCLI
import GitKit
import LocalHost
import Testing
import WorkspaceKit
@testable import MiketaReviewer

/// 「変更」ナビゲータ（T40。設計書 2.3。仕様 GIT-01〜GIT-03、GIT-10、WS-06、WS-07、NFR-06、NFR-09）
@MainActor
struct ChangesNavigatorTests {
    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!
    private static let mapping = RepositoryPathMapping(
        workspaceRoot: URL(filePath: "/repo", directoryHint: .isDirectory),
        workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
    )!

    private static func list(_ entries: [StatusEntry]) -> ChangeList {
        ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: zero), entries: entries), mapping: mapping)
    }

    private static func tracked(_ path: String, staged: ChangeKind?, unstaged: ChangeKind?, from original: String? = nil) -> StatusEntry {
        .tracked(TrackedChange(
            path: RepoPath(path), originalPath: original.map(RepoPath.init), staged: staged, unstaged: unstaged,
            headMode: .regular, indexMode: .regular, worktreeMode: .regular, headID: zero, indexID: zero
        ))
    }

    private static func item(_ group: ChangeGroup, _ path: String, _ kind: ChangeItemKind, original: String? = nil) -> ChangeItem {
        ChangeItem(group: group, path: RepoPath(path), originalPath: original.map(RepoPath.init), kind: kind, workspacePath: WorkspacePath(path))
    }

    // MARK: - 状態ごとの表示

    @Test func placeholderForEachState() {
        let loading = ChangesPresentation.placeholder(for: .loading)
        #expect(loading?.showsProgress == true)
        #expect(loading?.button == nil)
        #expect(ChangesPresentation.placeholder(for: .unchecked)?.showsProgress == true)
        // 制限モードは説明と信頼の切り替え（WS-07）
        #expect(ChangesPresentation.placeholder(for: .restricted)?.button == .trust)
        // リポジトリでないときは git init の提案（WS-06、GIT-10）
        #expect(ChangesPresentation.placeholder(for: .notRepository)?.button == .createRepository)
        // git が見つからないときと古いときは、理由と案内
        let notFound = ChangesPresentation.placeholder(for: .unavailable(GitError.gitNotFound(nil)))
        #expect(notFound?.message?.contains("xcode-select --install") == true)
        #expect(notFound?.button == nil)
        let tooOld = ChangesPresentation.placeholder(for: .unavailable(GitError.gitUnsupported(URL(filePath: "/usr/bin/git"), version: "git version 2.30.1")))
        #expect(tooOld?.message?.contains(GitVersion.minimum.description) == true)
        #expect(tooOld?.message?.contains("git version 2.30.1") == true)
        #expect(ChangesPresentation.placeholder(for: .unavailable(RepositoryError.workspaceOutsideWorkTree))?.button == nil)
        // 読み込み済みは一覧を出す
        let snapshot = RepositorySnapshot(
            location: RepositoryLocation(
                workTree: URL(filePath: "/repo"), gitDirectory: URL(filePath: "/repo/.git"), commonGitDirectory: URL(filePath: "/repo/.git")
            ),
            mapping: Self.mapping,
            status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: Self.zero), entries: [])
        )
        #expect(ChangesPresentation.placeholder(for: .loaded(snapshot)) == nil)
    }

    // MARK: - 行の表示と読み上げ（NFR-09）

    /// 状態は文字と言葉でも示す（色に頼らない）。読み上げはファイル名、状態、グループ
    @Test func rowsShowStatusAsLetterAndWords() {
        let kinds: [ChangeItemKind] = [.modified, .typeChanged, .added, .deleted, .renamed, .copied, .untracked, .conflict(.bothModified)]
        #expect(kinds.map(ChangesPresentation.letter(of:)) == ["M", "T", "A", "D", "R", "C", "?", "U"])
        #expect(Set(kinds.map(ChangesPresentation.name(of:))).count == kinds.count)

        let item = Self.item(.unstaged, "Sources/App/main.swift", .modified)
        #expect(ChangesPresentation.fileName(of: item.path) == "main.swift")
        #expect(ChangesPresentation.folder(of: item.path) == "Sources/App")
        let label = ChangesPresentation.accessibilityLabel(of: item)
        #expect(label.contains("main.swift"))
        #expect(label.contains(ChangesPresentation.name(of: .modified)))
        #expect(label.contains(ChangesPresentation.title(of: .unstaged)))

        let renamed = Self.item(.staged, "new.txt", .renamed, original: "old/name.txt")
        #expect(ChangesPresentation.accessibilityLabel(of: renamed).contains("old/name.txt"))
        #expect(ChangesPresentation.toolTip(of: renamed).contains("old/name.txt"))
        // 未追跡のディレクトリ（ネストしたリポジトリ）は末尾の / を除いた名前
        #expect(ChangesPresentation.fileName(of: RepoPath("vendor/lib/")) == "lib")
    }

    // MARK: - 破棄の確認（NFR-06。K7、K8）

    @Test func discardConfirmationNamesFilesAndUnsavedDocuments() {
        let one = ChangesPresentation.discardConfirmation(for: [Self.item(.unstaged, "a/b.txt", .modified)], unsavedDocumentNames: [])
        #expect(one.message.contains("b.txt"))
        #expect(!one.informativeText.contains("“b.txt”"))

        let two = ChangesPresentation.discardConfirmation(
            for: [Self.item(.unstaged, "a.txt", .modified), Self.item(.untracked, "n.txt", .untracked)],
            unsavedDocumentNames: ["a.txt"]
        )
        #expect(two.message.contains("2"))
        #expect(two.informativeText.contains("“a.txt”"))
    }

    /// 「キャンセル」が既定（Return）、「変更を破棄」は破壊的な操作で既定にしない
    @Test func discardAlertDefaultsToCancel() {
        let alert = ChangesAlert.makeDiscardAlert(ChangesPresentation.DiscardConfirmation(message: "m", informativeText: "i"))

        #expect(alert.buttons.count == 2)
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].title == ChangesPresentation.discardButtonTitle)
        #expect(alert.buttons[1].keyEquivalent == "")
        #expect(alert.buttons[1].hasDestructiveAction)
    }

    @Test func snapshotExclusionNotice() {
        let commit = Self.zero
        let plain = Snapshot(refName: "refs/miketa/x/local/000001-pre-discard", commit: commit, kind: .preDiscard, scope: .local, excluded: [])
        #expect(ChangesPresentation.snapshotExclusionNotice(for: plain) == nil)
        #expect(ChangesPresentation.snapshotExclusionNotice(for: nil) == nil)
        var excluded = plain
        excluded.excluded = [SnapshotExclusion(path: RepoPath("big.bin"), reason: .tooLarge(size: 20_000_000))]
        #expect(ChangesPresentation.snapshotExclusionNotice(for: excluded)?.informativeText.contains("big.bin") == true)
    }

    // MARK: - Finder に表示

    /// 削除したファイルとワークスペースの外のファイルは表示しない。同じパスは 1 つ
    @Test func revealablePathsSkipDeletedAndOutside() {
        var outside = Self.item(.unstaged, "../x.txt", .modified)
        outside.workspacePath = nil
        let paths = ChangesNavigatorViewController.revealablePaths(of: [
            Self.item(.staged, "a.txt", .added),
            Self.item(.unstaged, "a.txt", .modified),
            Self.item(.unstaged, "gone.txt", .deleted),
            outside,
        ])
        #expect(paths == [WorkspacePath("a.txt")])
    }

    // MARK: - ビュー

    private func makeController() throws -> (ChangesNavigatorViewController, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "changes-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = WorkspaceSession(rootURL: folder, host: try LocalWorkspaceHost(folder: folder))
        let controller = ChangesNavigatorViewController(session: session, commands: .live(), settings: EditorTestSupport.makeSettings())
        controller.loadViewIfNeeded()
        return (controller, folder)
    }

    @Test func changeRowShowsOnlyCompleteParentLabelsAsWidthChanges() throws {
        let cell = ChangeCellView(frame: NSRect(x: 0, y: 0, width: 210, height: 24))
        cell.configure(Self.item(.unstaged, "Notes/Greeting.swift", .modified), icon: NSImage(size: NSSize(width: 16, height: 16)))
        let fields = cell.subviews.compactMap { $0 as? NSTextField }
        let folder = try #require(fields.first { $0.stringValue == "Notes" })
        let name = try #require(cell.textField)
        cell.layoutSubtreeIfNeeded()
        #expect(!folder.isHidden)
        #expect(name.frame.width >= name.intrinsicContentSize.width - 1)
        cell.frame.size.width = 135
        cell.layoutSubtreeIfNeeded()
        #expect(folder.isHidden)
        cell.frame.size.width = 210
        cell.layoutSubtreeIfNeeded()
        #expect(!folder.isHidden)
    }

    /// 一覧はグループの行とファイルの行。ファイルの行だけを選べる
    @Test func listShowsGroupsAndFiles() throws {
        let (controller, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        let list = Self.list([
            Self.tracked("a.txt", staged: .modified, unstaged: .modified),
            .untracked(RepoPath("n.txt")),
        ])

        controller.apply(.list(list, refreshFailed: false))

        let outline = controller.outlineView
        #expect(outline.numberOfRows == 6)
        #expect(outline.item(atRow: 0) is GroupNode)
        outline.selectRowIndexes(IndexSet(0..<outline.numberOfRows), byExtendingSelection: false)
        #expect(controller.selectedItems.map(\.group) == [.staged, .unstaged, .untracked])
    }

    /// 制限モード（未確認を含む）では、行を選んでもステージ・アンステージ・破棄は無効（WS-07）
    @Test func operationsAreDisabledWhenNotTrusted() throws {
        let (controller, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }
        controller.apply(.list(Self.list([Self.tracked("a.txt", staged: nil, unstaged: .modified)]), refreshFailed: false))
        controller.outlineView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)

        for action in [
            #selector(ChangesNavigatorViewController.stageSelectedChanges(_:)),
            #selector(ChangesNavigatorViewController.unstageSelectedChanges(_:)),
            #selector(ChangesNavigatorViewController.discardSelectedChanges(_:)),
        ] {
            #expect(!controller.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
        }
        #expect(controller.validateMenuItem(NSMenuItem(title: "", action: #selector(ChangesNavigatorViewController.showInFinder(_:)), keyEquivalent: "")))
    }

    /// クリックした行の差分を開く。比較対象はグループの既定（K5）。シングルクリックはプレビュー、ダブルクリックは固定（DF-13）
    @Test func clickingRowOpensDiffWithGroupDefault() throws {
        let (controller, folder) = try makeController()
        defer {
            controller.session.close()
            try? FileManager.default.removeItem(at: folder)
        }
        controller.apply(.list(Self.list([
            Self.tracked("a.txt", staged: .modified, unstaged: .modified),
            .untracked(RepoPath("n.txt")),
        ]), refreshFailed: false))
        let outline = controller.outlineView
        let documents = controller.session.documents
        // 0: ステージ済み、1: a.txt、2: 未ステージ、3: a.txt、4: 未追跡、5: n.txt
        outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.openDiff(atRow: 1, presentation: .preview)
        let staged = try #require(documents.diffDocument(at: WorkspacePath("a.txt")!))
        #expect(staged.diff?.comparison == .indexToHead)
        #expect(staged.isPreview)

        outline.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        controller.openDiff(atRow: 3, presentation: .pinned)
        #expect(documents.diffDocument(at: WorkspacePath("a.txt")!) === staged)
        #expect(staged.diff?.comparison == .workingTreeToIndex)
        #expect(!staged.isPreview)

        controller.openDiff(atRow: 5, presentation: .pinned)
        #expect(documents.diffDocument(at: WorkspacePath("n.txt")!)?.diff?.comparison == .workingTreeToIndex)

        // グループの行と、複数選択のシングルクリックでは開かない
        let count = documents.documents.count
        controller.openDiff(atRow: 0, presentation: .pinned)
        outline.selectRowIndexes(IndexSet([1, 3]), byExtendingSelection: false)
        controller.openDiff(atRow: 1, presentation: .preview)
        #expect(documents.documents.count == count)
    }

    /// サブフォルダを開いたとき、ワークスペースの外の行はリポジトリのパスで差分を開く。同じパスでは同じタブを選ぶ（T55。K6）
    @Test func clickingOutsideRowOpensDiffByRepositoryPath() throws {
        let (controller, folder) = try makeController()
        defer {
            controller.session.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let subfolder = try #require(RepositoryPathMapping(
            workspaceRoot: URL(filePath: "/repo/app", directoryHint: .isDirectory),
            workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
        ))
        let invalid = RepoPath(bytes: [0x62, 0xFF, 0x2E, 0x74, 0x78, 0x74])
        controller.apply(.list(ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: Self.zero), entries: [
            Self.tracked("README.md", staged: nil, unstaged: .modified),
            Self.tracked("app/a.txt", staged: nil, unstaged: .modified),
            .untracked(invalid),
        ]), mapping: subfolder), refreshFailed: false))
        let outline = controller.outlineView
        let documents = controller.session.documents
        // 0: 未ステージ、1: README.md（外）、2: app/a.txt、3: 未追跡、4: UTF-8 でないパス
        outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        controller.openDiff(atRow: 1, presentation: .preview)
        let outside = try #require(documents.diffDocument(at: .outsideWorkspace(RepoPath("README.md"))))
        #expect(outside.diff?.comparison == .workingTreeToIndex)
        #expect(outside.isPreview)
        #expect(documents.diffDocument(at: WorkspacePath("README.md")!) == nil)

        controller.openDiff(atRow: 1, presentation: .pinned)
        #expect(documents.documents.count == 1)
        #expect(documents.selected === outside)
        #expect(!outside.isPreview)

        controller.openDiff(atRow: 2, presentation: .pinned)
        #expect(documents.diffDocument(at: WorkspacePath("a.txt")!) != nil)

        // UTF-8 でないパスは開けない
        let count = documents.documents.count
        controller.openDiff(atRow: 4, presentation: .pinned)
        #expect(documents.documents.count == count)
    }

    /// 次・前のファイルへ移ると、その行を選ぶ。差分は開かない（T45）
    @Test func selectingAnItemDoesNotOpenIt() throws {
        let (controller, folder) = try makeController()
        defer {
            controller.session.close()
            try? FileManager.default.removeItem(at: folder)
        }
        controller.apply(.list(Self.list([
            Self.tracked("a.txt", staged: .modified, unstaged: .modified),
            .untracked(RepoPath("n.txt")),
        ]), refreshFailed: false))
        let unstaged = Self.item(.unstaged, "a.txt", .modified).id
        controller.selectItem(unstaged)
        #expect(controller.selectedItems.map(\.id) == [unstaged])
        #expect(controller.session.documents.documents.isEmpty)
        // 一覧にない項目では選択を変えない
        controller.selectItem(Self.item(.staged, "n.txt", .modified).id)
        #expect(controller.selectedItems.map(\.path) == [RepoPath("a.txt")])
    }

    /// 状態の表示では一覧を隠す。変更がなければ一覧の上に「変更はありません」
    @Test func placeholderReplacesList() throws {
        let (controller, folder) = try makeController()
        defer { try? FileManager.default.removeItem(at: folder) }

        controller.apply(.placeholder(ChangesPresentation.placeholder(for: .notRepository)!))
        #expect(controller.outlineView.numberOfRows == 0)
        #expect(controller.preferredFirstResponder is NSButton)

        controller.apply(.list(Self.list([]), refreshFailed: true))
        #expect(controller.outlineView.numberOfRows == 0)
        #expect(controller.preferredFirstResponder === controller.outlineView)
    }
}
