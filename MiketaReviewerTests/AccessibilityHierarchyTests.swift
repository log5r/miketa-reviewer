import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ワークスペースのウィンドウのアクセシビリティの階層（T24。NFR-09、設計書 2.3、8.1）。
///
/// 一時フォルダをウィンドウで開き（画面には出さない）、アプリの中から `accessibilityChildren()` をたどって、
/// 操作できる要素に名前があること、独自に描いているビュー（タブバー、バナー、案内）の役割と子の並びを確かめる。
/// VoiceOver での読み上げそのものと、Accessibility Inspector の監査は手で確かめる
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
        return objects.compactMap { $0 as? NSObject }.flatMap { child -> [Element] in
            let grandchildren = Self.children(of: child, depth: depth + 1)
            guard let element = child as? NSAccessibilityProtocol, element.isAccessibilityElement() else {
                return grandchildren
            }
            return [Element(
                object: child,
                role: element.accessibilityRole(),
                label: element.accessibilityLabel(),
                title: element.accessibilityTitle(),
                identifier: element.accessibilityIdentifier(),
                children: grandchildren
            )]
        }
    }

    // MARK: - 操作できる要素の名前

    /// 操作できる要素（ボタン、タブ、欄、一覧など）には、読み上げる名前がある。画像は要素なら名前がある
    @Test(.timeLimit(.minutes(1))) func everyControlHasAName() async throws {
        let controller = try await openWindow()
        let window = try #require(controller.window)
        let elements = Self.children(of: window).flatMap(\.flattened)
        let named: Set<NSAccessibility.Role> = [
            .button, .radioButton, .checkBox, .popUpButton, .menuButton, .textField, .textArea, .outline, .table,
            .tabGroup, .slider, .incrementor, .image,
        ]
        let unnamed = elements.filter { element in
            // ウインドウの閉じる・しまう・拡大のボタンは AppKit のもので、VoiceOver は役割の説明（「閉じるボタン」など）で読む
            guard !String(describing: type(of: element.object)).hasPrefix("_NSTheme") else { return false }
            guard let role = element.role, named.contains(role) else { return false }
            return element.name == nil
        }
        #expect(unnamed.isEmpty, "\(unnamed)")
        // 確かめた範囲に、独自のビューと標準の部品が入っている
        let roles = Set(elements.compactMap(\.role))
        #expect(roles.isSuperset(of: [.tabGroup, .radioButton, .textArea, .outline, .group, .button]))
        await tearDown()
    }

    // MARK: - 独自のビュー

    /// 中央: 領域は「エディタ」、タブバーは「開いているファイル」で、タブは並び順のラジオボタン。本文はファイル名で読む。
    /// 行番号のガターは読ませない
    @Test(.timeLimit(.minutes(1))) func editorAreaTabsAndTextView() async throws {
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
    @Test(.timeLimit(.minutes(1))) func bannerIsANamedGroupWithNamedButtons() async throws {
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
    @Test(.timeLimit(.minutes(1))) func fileNoticeIsANamedGroup() async throws {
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
    @Test(.timeLimit(.minutes(1))) func navigatorAndFileTree() async throws {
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
