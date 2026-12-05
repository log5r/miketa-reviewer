import AgentKit
import AppKit
import DiffCore
import Foundation
import GitKit
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ワークスペースのウィンドウのアクセシビリティの階層（T24、T53。NFR-09、設計書 2.3、8.1）。
///
/// 一時フォルダをウィンドウで開き（画面には出さない）、アプリの中から `accessibilityChildren()` をたどって、
/// 操作できる要素に名前があること、独自に描いているビュー（タブバー、バナー、案内）の役割と子の並びを確かめる。
/// フェーズ 2 の画面（「変更」ナビゲータ、コミットの入力欄、差分のタブ、進行中の操作のバナー）も、それぞれのビューを
/// ウィンドウに入れて同じく確かめる（T53）。VoiceOver での読み上げそのものと、Accessibility Inspector の監査は手で確かめる
@MainActor
final class AccessibilityHierarchyTests {
    private let temporaryDirectory: URL
    private var controller: WorkspaceWindowController?
    private let pasteboard = NSPasteboard.withUniqueName()

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "AccessibilityHierarchyTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() async {
        if let controller {
            controller.window?.close()
            controller.session.close()
            await controller.stateKeeper.flush()
        }
        pasteboard.releaseGlobally()
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// 改行コードが混在するテキスト（バナーが出る）`mixed.txt` を固定のタブで、バイナリ `image.bin` をプレビューで開き、
    /// `mixed.txt` を選んだウィンドウ
    private func openWindow() async throws -> WorkspaceWindowController {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url.appending(path: "Sources"), withIntermediateDirectories: true)
        try Data("a\r\nb\nc\n".utf8).write(to: url.appending(path: "mixed.txt"))
        try Data([0, 1, 2, 0, 255]).write(to: url.appending(path: "image.bin"))
        try Data("x".utf8).write(to: url.appending(path: "Sources/main.swift"))
        let folder = try WorkspaceFolder(resolving: url)
        var commands = FileCommandEnvironment(pasteboard: pasteboard) { _ in }
        commands.fileOperationPrompter = FakeFileOperationPrompter()
        let controller = WorkspaceWindowController(
            session: WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url)),
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(
                storage: StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory)),
                workspaceID: folder.workspaceID
            ),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            fileCommands: commands
        )
        self.controller = controller
        await controller.prepare()
        _ = controller.window?.contentView
        controller.session.fileTree.loadRoot()
        await controller.session.fileTree.waitForPendingLoads()
        try #require(controller.splitViewController.navigatorViewController.fileNavigator).applyModelChanges()

        let documents = controller.session.documents
        let mixed = documents.open(path("mixed.txt"), presentation: .pinned)
        let binary = documents.open(path("image.bin"), presentation: .preview)
        await documents.waitForPendingLoads()
        documents.select(binary)
        await documents.waitForPendingLoads()
        documents.select(mixed)
        await documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        for document in [mixed, binary] {
            let documentController = try #require(controller.editorTabs.documentViewController(for: document))
            documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
            documentController.applyModelChanges()
        }
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        return controller
    }

    // MARK: - たどる

    /// アクセシビリティの要素の写し
    private struct Element: CustomStringConvertible {
        let object: NSObject
        let role: NSAccessibility.Role?
        let label: String?
        let title: String?
        let identifier: String?
        let children: [Element]

        /// 名前（ラベルか、題）
        var name: String? {
            [label, title].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }

        var description: String {
            "\(role?.rawValue ?? "?") \(identifier ?? "") \(type(of: object))"
        }

        /// 自分と子孫（深さ優先）
        var flattened: [Element] {
            [self] + children.flatMap(\.flattened)
        }
    }

    /// `object` の子をたどる。要素でないもの（AppKit がまとめて飛ばすもの）は、その子を自分の子として扱う
    private static func children(of object: NSObject, depth: Int = 0) -> [Element] {
        guard depth < 200, let protocolObject = object as? NSAccessibilityProtocol,
              let objects = protocolObject.accessibilityChildren() else { return [] }
        return objects.compactMap { $0 as? NSObject }.flatMap { (child: NSObject) -> [Element] in
            let grandchildren = Self.children(of: child, depth: depth + 1)
            guard let element = child as? NSAccessibilityProtocol, element.isAccessibilityElement() else {
                return grandchildren
            }
            // 1 つのセルを持つコントロール（ポップアップボタン、テキストの欄など）は、セルが要素になる。コントロールに設定した
            // 名前と識別子は、セルの値がなければコントロールの値を読む（UI テストはコントロールに設定した識別子で見つけられる）
            let control = (child as? NSCell)?.controlView as? NSAccessibilityProtocol
            return [Element(
                object: child,
                role: element.accessibilityRole(),
                label: element.accessibilityLabel()?.nonEmpty ?? control?.accessibilityLabel(),
                title: element.accessibilityTitle()?.nonEmpty ?? control?.accessibilityTitle(),
                identifier: element.accessibilityIdentifier()?.nonEmpty ?? control?.accessibilityIdentifier()?.nonEmpty,
                children: grandchildren
            )]
        }
    }

    // MARK: - 操作できる要素の名前

    /// 名前が要る役割。操作できる要素（ボタン、タブ、欄、一覧など）と、要素にした画像
    private static let rolesNeedingNames: Set<NSAccessibility.Role> = [
        .button, .radioButton, .checkBox, .popUpButton, .menuButton, .textField, .textArea, .outline, .table,
        .tabGroup, .slider, .incrementor, .image,
    ]

    /// 名前が要るのに名前のない要素
    private static func unnamedControls(in elements: [Element]) -> [Element] {
        elements.filter { element in
            // ウインドウの閉じる・しまう・拡大のボタンは AppKit のもので、VoiceOver は役割の説明（「閉じるボタン」など）で読む
            guard !String(describing: type(of: element.object)).hasPrefix("_NSTheme") else { return false }
            guard let role = element.role, rolesNeedingNames.contains(role) else { return false }
            return element.name == nil
        }
    }

    /// 操作できる要素（ボタン、タブ、欄、一覧など）には、読み上げる名前がある。画像は要素なら名前がある
    @Test(.timeLimit(.minutes(5))) func everyControlHasAName() async throws {
        let controller = try await openWindow()
        let window = try #require(controller.window)
        let elements = Self.children(of: window).flatMap(\.flattened)
        let unnamed = Self.unnamedControls(in: elements)
        #expect(unnamed.isEmpty, "\(unnamed)")
        // 確かめた範囲に、独自のビューと標準の部品が入っている
        let roles = Set(elements.compactMap(\.role))
        #expect(roles.isSuperset(of: [.tabGroup, .radioButton, .textArea, .outline, .group, .button]))
        await tearDown()
    }

    // MARK: - フェーズ 2 の画面の名前（T53）

    /// `view` の中で、名前が要るのに名前のない要素。`view` を `window` に入れてレイアウトしてからたどる
    private static func unnamedControls(in view: NSView, size: NSSize = NSSize(width: 600, height: 400)) -> (all: [Element], unnamed: [Element]) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        window.layoutIfNeeded()
        let elements = children(of: window).flatMap(\.flattened)
        return (elements, unnamedControls(in: elements))
    }

    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!

    /// 「変更」ナビゲータ（T40）: 一覧、状態の表示のボタン、コミットの入力欄（T47）の操作できる要素に名前がある。
    /// 一覧は「変更」と読む
    @Test func changesNavigatorControlsHaveNames() throws {
        let folder = temporaryDirectory.appending(path: "Changes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = WorkspaceSession(rootURL: folder, host: try LocalWorkspaceHost(folder: folder))
        defer { session.close() }
        let navigator = ChangesNavigatorViewController(session: session, commands: .live(), settings: EditorTestSupport.makeSettings())
        navigator.loadViewIfNeeded()
        let mapping = try #require(RepositoryPathMapping(workspaceRoot: folder, workTree: folder))
        let entry = StatusEntry.tracked(TrackedChange(
            path: RepoPath("a.txt"), originalPath: nil, staged: .modified, unstaged: .modified,
            headMode: .regular, indexMode: .regular, worktreeMode: .regular, headID: Self.zero, indexID: Self.zero
        ))
        let status = RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: Self.zero), entries: [entry, .untracked(RepoPath("n.txt"))])
        navigator.apply(.list(ChangeList(status: status, mapping: mapping), refreshFailed: true))
        // コミットの入力欄は読み込み済みのときだけ出るので、ここでは隠したまま別に確かめる
        navigator.commitController.view.isHidden = false

        let list = Self.unnamedControls(in: navigator.view)
        #expect(list.unnamed.isEmpty, "\(list.unnamed)")
        let outline = try #require(list.all.first { $0.identifier == ChangesNavigatorViewController.outlineAccessibilityIdentifier })
        #expect(outline.role == .outline)
        #expect(outline.label == ChangesPresentation.navigatorTitle)
        // コミットの入力欄: 件名、本文、Amend、Sign-off、コミットのボタン
        let commitIdentifiers = [
            CommitViewController.Identifier.subject, CommitViewController.Identifier.body, CommitViewController.Identifier.amend,
            CommitViewController.Identifier.signOff, CommitViewController.Identifier.commit,
        ]
        for identifier in commitIdentifiers {
            let element = try #require(list.all.first { $0.identifier == identifier }, "\(identifier)")
            #expect(element.name != nil, "\(identifier)")
        }

        // 状態の表示（リポジトリでないときの git init の提案）のボタン
        navigator.apply(.placeholder(try #require(ChangesPresentation.placeholder(for: .notRepository))))
        let placeholder = Self.unnamedControls(in: navigator.view)
        #expect(placeholder.unnamed.isEmpty, "\(placeholder.unnamed)")
        #expect(placeholder.all.contains { $0.identifier == ChangesNavigatorViewController.createRepositoryButtonAccessibilityIdentifier })
    }

    /// 進行中の操作のバナー（T49）: 本文を名前にしたグループで、ボタンに名前がある
    @Test func operationBannerControlsHaveNames() throws {
        let banner = OperationBannerViewController()
        banner.loadViewIfNeeded()
        let content = try #require(OperationBannerContent.make(
            status: InProgressOperationStatus(operation: .rebase, conflictCount: 1),
            blocker: { _ in nil }, canCommit: true
        ))
        banner.apply(content)
        let result = Self.unnamedControls(in: banner.view, size: NSSize(width: 600, height: 80))
        #expect(result.unnamed.isEmpty, "\(result.unnamed)")
        let group = try #require(result.all.first { $0.identifier == EditorBannerKind.inProgressOperation.accessibilityIdentifier })
        #expect(group.role == .group)
        #expect(group.label == content.message)
        #expect(group.flattened.filter { $0.role == .button }.map(\.name) == content.buttons.map(\.title))
    }

    /// 差分のタブ（T42、T43）: 操作できる要素に名前がある。比較対象のポップアップボタンは「比較」の名前で、差分の表は表として読む
    @Test(.timeLimit(.minutes(5))) func diffTabControlsHaveNames() async throws {
        let fixture = try EditorTabsFixture(files: ["a.txt": Data("one\ntwo\n".utf8)], in: temporaryDirectory)
        defer { fixture.tearDown() }
        let loader = FakeDiffLoader()
        fixture.documents.diffLoader = loader
        let content = try await DiffViewContent.make(title: "a.txt", old: "one\ntwo\n", new: "one\nTWO\n")
        loader.results[.workingTreeToIndex] = .loaded(DiffTabContent(
            body: .text(TextDiff(diff: content.diff, oldLines: content.oldLines, newLines: content.newLines))
        ))
        fixture.documents.openDiff(WorkspacePath("a.txt")!, comparison: .workingTreeToIndex, presentation: .pinned)
        fixture.tabs.applyModelChanges()
        let controller = try #require(fixture.tabs.selectedDiffTabViewController)
        _ = controller.view
        controller.applyModelChanges()
        fixture.window.contentView?.layoutSubtreeIfNeeded()

        let elements = Self.children(of: fixture.window).flatMap(\.flattened)
        let unnamed = Self.unnamedControls(in: elements)
        #expect(unnamed.isEmpty, "\(unnamed)")
        let popUp = try #require(elements.first { $0.identifier == DiffTabViewController.comparisonAccessibilityIdentifier })
        #expect(popUp.role == .popUpButton)
        #expect(popUp.label == DiffTabPresentation.comparisonLabel)
        let table = try #require(elements.first { $0.identifier == DiffViewController.tableAccessibilityIdentifier })
        #expect(table.role == .table)
        // 差分のタブもタブバーのラジオボタンで、名前はファイル名と差分であること（エディタのタブと聞き分ける）
        let tabBar = try #require(elements.first { $0.identifier == EditorTabBarView.accessibilityIdentifierValue })
        #expect(tabBar.children.map(\.role) == [.radioButton])
        let tabName = try #require(tabBar.children.first?.label)
        #expect(tabName.hasPrefix("a.txt"))
        #expect(tabName != "a.txt")
    }

    // MARK: - フェーズ 3 の画面の名前（T77）

    /// 対話パネル（T64〜T70）: 会話の一覧は「会話」、パネルは名前のある group。発言、応答、ツール、権限要求、ターンの要約の
    /// 行を並べても、操作できる要素（開閉、権限への応答、差分を表示、入力欄、送る）に名前がある。自分の発言は「あなた」と読む
    @Test func agentPanelControlsHaveNames() throws {
        let model = AgentPanelModel(area: nil, hosting: nil, isTrusted: { true }, isRepository: { true })
        let panel = AgentPanelViewController(model: model)
        let request = PermissionRequest(
            id: PermissionRequestID("request-1"),
            toolCall: ToolCall(id: ToolCallID("tool-2"), name: "Bash", kind: .execute, title: "swift test", status: .pending, rawInput: nil),
            options: [.allowOnce, .allowAlways, .rejectOnce]
        )
        let summary = TurnSummaryRecord(
            turn: "turn-1", stopReason: .endTurn,
            start: TurnSummaryRecord.SnapshotReference(refName: "refs/miketa/wt/s1/000001-turn-start", commit: String(repeating: "a", count: 40)),
            end: TurnSummaryRecord.SnapshotReference(refName: "refs/miketa/wt/s1/000002-turn-end", commit: String(repeating: "b", count: 40)),
            comparison: .compared([TurnSummaryRecord.ChangedFile(kind: .modified, path: "Sources/a.swift")]),
            headChanged: false, excluded: []
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = panel
        window.setContentSize(NSSize(width: 360, height: 900))
        window.layoutIfNeeded()
        panel.update([
            ConversationItem(id: 0, content: .userMessage("turn-1", [.text("Fix the tests")])),
            ConversationItem(id: 1, content: .thought(text: "Looking at the failures", messageID: "t1")),
            ConversationItem(id: 2, content: .toolCall(ToolCall(id: ToolCallID("tool-1"), name: "Read", kind: .read, title: "a.swift"))),
            ConversationItem(id: 3, content: .permissionRequest(request, .pending)),
            ConversationItem(id: 4, content: .agentMessage(text: "Fixed **two** tests.", messageID: "m1")),
            ConversationItem(id: 5, content: .turnSummary(summary)),
        ])

        window.layoutIfNeeded()
        panel.tableView.layoutSubtreeIfNeeded()

        let elements = Self.children(of: window).flatMap(\.flattened)
        #expect(Self.unnamedControls(in: elements).isEmpty, "\(Self.unnamedControls(in: elements))")
        let group = try #require(elements.first { $0.object === panel.view })
        #expect(group.role == .group)
        #expect(group.label == AgentStrings.panelTitle)
        let conversation = try #require(elements.first { $0.object === panel.tableView })
        #expect(conversation.label == AgentStrings.conversation)
        #expect(elements.contains { $0.identifier == ChatInputTextView.accessibilityIdentifierValue && $0.name == AgentStrings.messageField })
        // 行は AppKit の行の要素（NSAccessibilityProtocol ではない）なので、行のセルのビューの中をたどる
        let tableView = panel.tableView
        #expect(tableView.accessibilityRows()?.count == 6)
        let rows = try (0..<tableView.numberOfRows).map { row in
            let cell = try #require(tableView.view(atColumn: 0, row: row, makeIfNecessary: true))
            return Self.children(of: cell).flatMap(\.flattened)
        }
        // 行の本文（読み取り専用のテキストビュー）は、ラベルの代わりに本文（値）で読む。自分の発言だけ「あなた」と添える
        let bodies = rows.flatMap { $0.filter { $0.identifier?.hasPrefix("agent-row-") == true && $0.role == .textArea } }
        #expect(bodies.count == 6)
        #expect(bodies.allSatisfy { (($0.object as? NSAccessibilityProtocol)?.accessibilityValue() as? String)?.isEmpty == false })
        let unnamedInRows = rows.flatMap { Self.unnamedControls(in: $0) }.filter { element in !bodies.contains { $0.object === element.object } }
        #expect(unnamedInRows.isEmpty, "\(unnamedInRows)")
        #expect(rows[0].contains { $0.label == AgentStrings.you })
        #expect(!rows[4].contains { $0.label == AgentStrings.you })
        // 思考とツールの行は開閉の三角を持ち、「詳細を表示」と読む
        #expect(rows[1].contains { $0.role == .disclosureTriangle && $0.name == AgentStrings.showDetails })
        // 権限要求への応答のボタンは、題で読む
        let permissionButtons = rows[3].filter { $0.role == .button }.compactMap(\.name)
        #expect(Set(permissionButtons).isSuperset(of: [AgentStrings.allowOnce, AgentStrings.allowAlways]))
        // ターンの要約のファイルは、パスで読むリンク
        #expect(rows[5].contains { $0.role == .link && $0.name == "Sources/a.swift" })
        // ターンの要約は「このセッション全体の変更を表示」を持つ
        #expect(rows[5].contains { $0.role == .button && $0.name == AgentStrings.showSessionChanges })
    }

    // MARK: - 独自のビュー

    /// 中央: 領域は「エディタ」、タブバーは「開いているファイル」で、タブは並び順のラジオボタン。本文はファイル名で読む。
    /// 行番号のガターは読ませない
    @Test(.timeLimit(.minutes(5))) func editorAreaTabsAndTextView() async throws {
        let controller = try await openWindow()
        let window = try #require(controller.window)
        let elements = Self.children(of: window).flatMap(\.flattened)

        let area = try #require(elements.first { $0.identifier == EditorAreaViewController.accessibilityIdentifier })
        #expect(area.role == .group)
        #expect(area.label == String(localized: "Editor", comment: "Accessibility label of the center area of the window, and the Editor pane of Settings"))
        let tabBar = try #require(area.flattened.first { $0.identifier == EditorTabBarView.accessibilityIdentifierValue })
        #expect(tabBar.role == .tabGroup)
        #expect(tabBar.label == String(localized: "Open Files", comment: "Accessibility label of the tab bar above the editor"))
        #expect(tabBar.children.map(\.role) == [.radioButton, .radioButton])
        #expect(tabBar.children.map(\.identifier) == ["editor-tab:mixed.txt", "editor-tab:image.bin"])
        #expect(tabBar.children.map(\.label) == ["mixed.txt", "image.bin"])
        let tabs = try tabBar.children.map { try #require($0.object as? EditorTabItemView) }
        #expect(tabs.map { $0.accessibilityValue() as? NSNumber } == [1, 0])
        #expect(tabs.map { $0.accessibilityRoleDescription() } == [
            String(localized: "Tab", comment: "Accessibility role description of a tab above the editor"),
            String(localized: "Preview Tab", comment: "Accessibility role description of a preview tab above the editor. The file in it is replaced when another file is previewed"),
        ])
        #expect(tabs.allSatisfy { $0.accessibilityCustomActions()?.count == 1 })

        let textArea = try #require(elements.first { $0.role == .textArea && $0.identifier == CodeTextView.accessibilityIdentifierValue })
        #expect(textArea.label == "mixed.txt")
        #expect(!elements.contains { $0.identifier == LineNumberGutter.accessibilityIdentifierValue })
        await tearDown()
    }

    /// 改行コードの混在のバナー: 本文を名前にしたグループで、閉じるボタンに名前がある。本文より前（上）に読む
    @Test(.timeLimit(.minutes(5))) func bannerIsANamedGroupWithNamedButtons() async throws {
        let controller = try await openWindow()
        let window = try #require(controller.window)
        let elements = Self.children(of: window).flatMap(\.flattened)
        let banner = try #require(elements.first { $0.identifier == EditorBannerKind.mixedLineEndings.accessibilityIdentifier })
        #expect(banner.role == .group)
        #expect(banner.label?.isEmpty == false)
        let buttons = banner.flattened.filter { $0.role == .button }
        #expect(buttons.map(\.name) == [String(localized: "Close", comment: "Button that closes a banner above the editor")])
        let bannerIndex = try #require(elements.firstIndex { $0.object === banner.object })
        let textIndex = try #require(elements.firstIndex { $0.role == .textArea })
        #expect(bannerIndex < textIndex)
        await tearDown()
    }

    /// 衝突のバナー（T13）: 操作のボタンが文言の順に並び、閉じるボタンはない
    @Test func conflictBannerButtonsAreNamedInOrder() {
        let banner = EditorBannerView(
            kind: .diskConflict, style: .warning, message: "message",
            actions: [.init(title: "Keep", handler: {}), .init(title: "Load", handler: {})],
            onClose: nil
        )
        let elements = Self.children(of: banner).flatMap(\.flattened)
        #expect(banner.accessibilityRole() == .group)
        #expect(banner.accessibilityLabel() == "message")
        #expect(elements.filter { $0.role == .button }.map(\.name) == ["Keep", "Load"])
    }

    /// バイナリの案内: 見出しを名前、説明をヘルプにしたグループで、2 つのボタンに名前がある
    @Test(.timeLimit(.minutes(5))) func fileNoticeIsANamedGroup() async throws {
        let controller = try await openWindow()
        let documents = controller.session.documents
        documents.select(try #require(documents.document(at: path("image.bin"))))
        controller.editorTabs.applyModelChanges()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let window = try #require(controller.window)
        let elements = Self.children(of: window).flatMap(\.flattened)
        let notice = try #require(elements.first { $0.identifier == FileNotice.Kind.binary.accessibilityIdentifier })
        #expect(notice.role == .group)
        #expect(notice.label == "image.bin")
        #expect((notice.object as? FileNoticeView)?.accessibilityHelp()?.isEmpty == false)
        #expect(notice.flattened.filter { $0.role == .button }.map(\.name) == [
            FileCommandTitles.quickLook,
            String(localized: "Open with Default App", comment: "Button shown for a file that can't be shown in the editor. Opens the file in the app that macOS uses for its type"),
        ])
        await tearDown()
    }

    /// サイドバー: 領域は「ナビゲータ」、ツリーは「ファイル」。行は名前で読む（アイコンは読まない）
    @Test(.timeLimit(.minutes(5))) func navigatorAndFileTree() async throws {
        let controller = try await openWindow()
        let window = try #require(controller.window)
        let elements = Self.children(of: window).flatMap(\.flattened)
        let navigator = try #require(elements.first { $0.identifier == NavigatorViewController.accessibilityIdentifier })
        #expect(navigator.role == .group)
        #expect(navigator.label == String(localized: "Navigator", comment: "Accessibility label of the left sidebar area"))
        let outline = try #require(navigator.flattened.first { $0.role == .outline })
        #expect(outline.label == String(localized: "Files", comment: "Name of the navigator that shows the file tree"))
        // 行は AppKit の行の要素（NSAccessibilityProtocol ではない）なので、行のセルのビューで確かめる。
        // 名前の文字の要素（識別子は相対パス。設計書 2.5）が表示順に並び、アイコンは要素にしない
        let outlineView = try #require(outline.object as? NSOutlineView)
        #expect(outlineView.accessibilityRows()?.count == outlineView.numberOfRows)
        let cells = try (0..<outlineView.numberOfRows).map { row in
            try #require(outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileTreeCellView)
        }
        let paths = (0..<outlineView.numberOfRows).compactMap { (outlineView.item(atRow: $0) as? FileTreeNode)?.path.description }
        #expect(Set(paths) == ["Sources", "image.bin", "mixed.txt"])
        #expect(cells.map { $0.nameField.cell?.accessibilityIdentifier() } == paths)
        #expect(cells.map(\.nameField.stringValue) == paths)
        #expect(cells.allSatisfy { $0.imageView?.isAccessibilityElement() == false })
        await tearDown()
    }

    /// タブの選択と読み上げの名前の変化を、VoiceOver に知らせる（フォーカスの外から ⇧⌘] で選んだときも読み直させる）
    @Test func tabPostsNotificationsWhenSelectionAndNameChange() {
        let item = EditorTabBarItem(id: ObjectIdentifier(NSObject()), name: "a.txt", relativePath: "a.txt", isPreview: true)
        let tab = EditorTabItemView(item: item, icon: NSImage())
        var notifications: [NSAccessibility.Notification] = []
        tab.postAccessibilityNotification = { notifications.append($0) }
        tab.isSelected = true
        tab.item.isEdited = true
        tab.item.isPreview = false
        // 名前や役割の説明に関わらない変化では知らせない
        tab.item.relativePath = "b/a.txt"
        tab.isSelected = true
        #expect(notifications == [.valueChanged, .titleChanged, .titleChanged])
        #expect(tab.accessibilityLabel() == String(localized: "\("a.txt"), Edited", comment: "Accessibility label of an editor tab with unsaved changes. The argument is the file name"))
    }
}

private extension String {
    /// 空なら nil
    var nonEmpty: String? { isEmpty ? nil : self }
}
