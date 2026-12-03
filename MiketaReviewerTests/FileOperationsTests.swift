import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// ツリーからのファイル操作（T14。仕様 FT-02、FT-06、NFR-06。設計書 2.5）。一時フォルダを開き、画面には出さない。
///
/// セッションは監視しないので、操作の結果の行は `notifyChange` で監視から届いたときと同じく渡す。
/// ゴミ箱はテストごとの一時ディレクトリで、ユーザーのゴミ箱に触れない
@MainActor
final class FileOperationsTests {
    private let temporaryDirectory: URL
    private var fixtures: [FileNavigatorFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "FileOperationsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeFixture(_ files: [String]) async throws -> FileNavigatorFixture {
        let fixture = try await FileNavigatorFixture(files: files, in: temporaryDirectory)
        fixtures.append(fixture)
        return fixture
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    private func menuItem(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "", action: action, keyEquivalent: "")
    }

    private func exists(_ relative: String, in fixture: FileNavigatorFixture) -> Bool {
        FileManager.default.fileExists(atPath: fixture.folder.appending(path: relative).path(percentEncoded: false))
    }

    /// 選んでいる行の相対パス（表示順）
    private func selectedPaths(_ fixture: FileNavigatorFixture) -> [String] {
        fixture.controller.selectedNodes.map(\.path.description)
    }

    /// 編集欄（フィールドエディタ）
    private func fieldEditor(_ fixture: FileNavigatorFixture) throws -> NSTextView {
        let editing = try #require(fixture.controller.nameEditing)
        return try #require(editing.cell.nameField.currentEditor() as? NSTextView)
    }

    /// 選んでいる範囲に `text` を打ち、`command`（Return なら `insertNewline:`）を送る
    private func type(_ text: String, then command: Selector, in fixture: FileNavigatorFixture) throws {
        let editor = try fieldEditor(fixture)
        if !text.isEmpty || editor.selectedRange().length > 0 {
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        editor.doCommand(by: command)
    }

    /// 実行中のファイル操作が終わるのを待つ
    private func finishOperation(_ fixture: FileNavigatorFixture) async {
        await fixture.controller.fileOperationTask?.value
    }

    // MARK: - 名前の編集（FT-06）

    /// Return で名前の編集を始め、ファイルは拡張子の前、フォルダは全体を選ぶ。Esc で元に戻す
    @Test func returnStartsEditingAndEscapeCancels() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["main.swift", "Sources.d/"])
        fixture.select(["main.swift"])
        fixture.window.makeFirstResponder(fixture.outlineView)

        fixture.outlineView.keyDown(with: KeyEvents.returnKey(window: fixture.window))

        let editing = try #require(fixture.controller.nameEditing)
        #expect(editing.node.path == path("main.swift"))
        let editor = try fieldEditor(fixture)
        #expect(editor.string == "main.swift")
        #expect(editor.selectedRange() == NSRange(location: 0, length: 4))
        // 識別子は名前の要素に付けたまま、VoiceOver には「名前」と読ませる
        #expect(editing.cell.nameField.cell?.accessibilityIdentifier() == "main.swift")
        #expect(editing.cell.nameField.cell?.accessibilityLabel() == FileOperationStrings.nameFieldLabel)
        // 編集の間は、ほかのファイル操作を始めない
        #expect(!fixture.controller.validateMenuItem(menuItem(#selector(FileNavigatorViewController.createFile(_:)))))

        try type("other", then: #selector(NSResponder.cancelOperation(_:)), in: fixture)

        #expect(fixture.controller.nameEditing == nil)
        #expect(!editing.cell.nameField.isEditable)
        #expect(editing.cell.nameField.stringValue == "main.swift")
        #expect(editing.cell.nameField.cell?.accessibilityLabel() == nil)
        #expect(fixture.window.firstResponder === fixture.outlineView)
        #expect(fixture.controller.fileOperationTask == nil)
        #expect(exists("main.swift", in: fixture))

        // フォルダは名前の全体を選ぶ
        fixture.select(["Sources.d"])
        fixture.controller.renameFileItem(nil)
        #expect(try fieldEditor(fixture).selectedRange() == NSRange(location: 0, length: 9))
        try type("", then: #selector(NSResponder.cancelOperation(_:)), in: fixture)
    }

    /// 打った名前を Return で確定すると名前が変わり、届いた新しい行を選ぶ
    @Test func returnCommitsTheNameAndSelectsTheRenamedRow() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "c.txt"])
        fixture.select(["a.txt"])
        fixture.controller.renameFileItem(nil)

        try type("b", then: #selector(NSResponder.insertNewline(_:)), in: fixture)
        // 監視から届くまで、行は入力した名前を表示する
        #expect(fixture.outlineView.view(atColumn: 0, row: fixture.row(of: "a.txt"), makeIfNecessary: false)
            .flatMap { ($0 as? FileTreeCellView)?.nameField.stringValue } == "b.txt")
        await finishOperation(fixture)

        #expect(!exists("a.txt", in: fixture))
        #expect(exists("b.txt", in: fixture))
        await fixture.notifyChange(["a.txt", "b.txt"])
        #expect(fixture.rowPaths == ["b.txt", "c.txt"])
        #expect(selectedPaths(fixture) == ["b.txt"])
        #expect(fixture.window.firstResponder === fixture.outlineView)
    }

    /// 失敗はシートで知らせ、閉じたら入力した名前のまま編集をやり直す
    @Test func renameFailureIsReportedAndEditingResumes() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        fixture.select(["a.txt"])
        fixture.controller.renameFileItem(nil)

        try type("b", then: #selector(NSResponder.insertNewline(_:)), in: fixture)
        await finishOperation(fixture)

        #expect(fixture.prompter.failures == [ErrorPresenter.content(
            forFileOperation: .rename, name: "a.txt", error: WorkspaceError.invalidName(.alreadyExists("b.txt"))
        )])
        let editing = try #require(fixture.controller.nameEditing)
        #expect(editing.node.path == path("a.txt"))
        #expect(try fieldEditor(fixture).string == "b.txt")
        #expect(exists("a.txt", in: fixture))

        try type("", then: #selector(NSResponder.cancelOperation(_:)), in: fixture)
        #expect(editing.cell.nameField.stringValue == "a.txt")
    }

    /// 空の名前と変わらない名前は、取り消しと同じく元に戻す（Finder と同じ）
    @Test func emptyOrUnchangedNameKeepsTheOriginal() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])
        fixture.select(["a.txt"])

        fixture.controller.renameFileItem(nil)
        let editor = try fieldEditor(fixture)
        editor.selectAll(nil)
        try type("", then: #selector(NSResponder.deleteBackward(_:)), in: fixture)
        #expect(editor.string.isEmpty)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(fixture.controller.fileOperationTask == nil)
        #expect(fixture.prompter.failures.isEmpty)

        fixture.controller.renameFileItem(nil)
        try fieldEditor(fixture).doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(fixture.controller.nameEditing == nil)
        #expect(fixture.controller.fileOperationTask == nil)
        #expect(exists("a.txt", in: fixture))
    }

    /// 名前の編集は対象が 1 つのときだけ
    @Test func renameNeedsExactlyOneTarget() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        let rename = menuItem(#selector(FileNavigatorViewController.renameFileItem(_:)))

        #expect(!fixture.controller.validateMenuItem(rename))
        fixture.select(["a.txt", "b.txt"])
        #expect(!fixture.controller.validateMenuItem(rename))
        fixture.outlineView.keyDown(with: KeyEvents.returnKey(window: fixture.window))
        #expect(fixture.controller.nameEditing == nil)
        fixture.select(["b.txt"])
        #expect(fixture.controller.validateMenuItem(rename))
    }

    // MARK: - 作成（FT-02）

    /// 閉じているフォルダを選んで新規ファイル: そのフォルダを展開して中に作り、届いたら名前の編集を始める
    @Test func newFileIsCreatedInTheSelectedFolderAndEditedWhenItArrives() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/main.swift", "README.md"])
        fixture.select(["Sources"])
        let untitled = "Sources/" + FileOperationStrings.untitledFile

        fixture.controller.createFile(nil)
        #expect(fixture.tree.expandedPaths.contains(path("Sources")))
        await finishOperation(fixture)

        #expect(FileManager.default.contents(atPath: fixture.folder.appending(path: untitled).path(percentEncoded: false)) == Data())
        await fixture.settle()
        await fixture.notifyChange([untitled])
        #expect(selectedPaths(fixture) == [untitled])
        let editing = try #require(fixture.controller.nameEditing)
        #expect(editing.node.path == path(untitled))
        // 拡張子のない名前は全体を選ぶ
        #expect(try fieldEditor(fixture).selectedRange() == NSRange(location: 0, length: (FileOperationStrings.untitledFile as NSString).length))

        try type("new.swift", then: #selector(NSResponder.insertNewline(_:)), in: fixture)
        await finishOperation(fixture)
        #expect(exists("Sources/new.swift", in: fixture))
        await fixture.notifyChange([untitled, "Sources/new.swift"])
        #expect(selectedPaths(fixture) == ["Sources/new.swift"])
    }

    /// 同じ名前があれば番号を付ける。ファイルを選んでいればその親に作る
    @Test func newFolderNextToTheSelectedFileIsNumbered() async throws {
        defer { tearDown() }
        let untitled = FileOperationStrings.untitledFolder
        let fixture = try await makeFixture(["Sources/a.txt", "Sources/\(untitled)/"])
        await fixture.expandAsUser("Sources")
        fixture.select(["Sources/a.txt"])

        fixture.controller.createFolder(nil)
        await finishOperation(fixture)

        var isDirectory: ObjCBool = false
        let created = fixture.folder.appending(path: "Sources/\(untitled) 2").path(percentEncoded: false)
        #expect(FileManager.default.fileExists(atPath: created, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    /// 行のない場所のコンテキストメニューは新規ファイルと新規フォルダ（とペースト。T24）で、選択にかかわらずルートに作る
    @Test func backgroundMenuCreatesAtTheRoot() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/a.txt"])
        await fixture.expandAsUser("Sources")
        fixture.select(["Sources/a.txt"])
        let menu = try #require(fixture.outlineView.backgroundMenu)
        #expect(menu.items.map(\.action) == [
            #selector(FileNavigatorViewController.createFile(_:)), #selector(FileNavigatorViewController.createFolder(_:)),
            nil, #selector(NSText.paste(_:)),
        ])
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.target === fixture.controller })
        let newFolder = try #require(menu.items.first { $0.action == #selector(FileNavigatorViewController.createFolder(_:)) })
        #expect(fixture.controller.validateMenuItem(newFolder))

        fixture.controller.createFolder(newFolder)
        await finishOperation(fixture)

        #expect(exists(FileOperationStrings.untitledFolder, in: fixture))
        #expect(!exists("Sources/" + FileOperationStrings.untitledFolder, in: fixture))
    }

    /// 届く前に利用者が選択を変えたら、届いた行を選ばず、名前の編集も始めない
    @Test func selectionChangeBeforeTheRowArrivesCancelsEditing() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])

        fixture.controller.createFile(nil)
        await finishOperation(fixture)
        fixture.select(["a.txt"])
        await fixture.notifyChange([FileOperationStrings.untitledFile])

        #expect(fixture.rowPaths.contains(FileOperationStrings.untitledFile))
        #expect(selectedPaths(fixture) == ["a.txt"])
        #expect(fixture.controller.nameEditing == nil)
    }

    /// 編集している行がモデルの更新で作り直されても、編集を続ける。行が消えたら編集をやめる
    @Test func editingSurvivesReloadsAndEndsWhenTheRowIsRemoved() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        fixture.select(["a.txt"])
        fixture.controller.renameFileItem(nil)
        let editing = try #require(fixture.controller.nameEditing)

        // 内容が変わった（行の作り直しの対象になる）
        try Data("changed".utf8).write(to: fixture.folder.appending(path: "a.txt"))
        await fixture.notifyChange(["a.txt"])
        #expect(fixture.controller.nameEditing?.cell === editing.cell)
        #expect(editing.cell.hasFieldEditor)

        try FileManager.default.removeItem(at: fixture.folder.appending(path: "a.txt"))
        await fixture.notifyChange(["a.txt"])
        #expect(fixture.controller.nameEditing == nil)
        #expect(fixture.controller.fileOperationTask == nil)
    }

    // MARK: - 複製（FT-02）

    /// 親と子を選んでいれば親だけを複製し、届いた複製の行を選ぶ
    @Test func duplicateCopiesOutermostItemsAndSelectsTheCopies() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt"])
        await fixture.expandAsUser("Sources")
        fixture.select(["a.txt", "Sources", "Sources/b.txt"])

        fixture.controller.duplicateFileItems(nil)
        await finishOperation(fixture)

        // 語はテストのホストの言語に従う（英語なら「a copy.txt」、日本語なら「a のコピー.txt」）
        let word = FileOperationStrings.copyWord
        #expect(exists("a \(word).txt", in: fixture))
        #expect(exists("Sources \(word)/b.txt", in: fixture))
        #expect(!exists("Sources/b \(word).txt", in: fixture))
        await fixture.notifyChange(["a \(word).txt", "Sources \(word)"])
        #expect(selectedPaths(fixture) == ["a \(word).txt", "Sources \(word)"])
    }

    // MARK: - ゴミ箱（FT-02、NFR-06）

    /// ⌘⌫ で、確かめずにゴミ箱（テストではその代わりのディレクトリ）に入れる。行は監視から届いて消える
    @Test func commandDeleteMovesToTrashWithoutConfirmation() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "Sources/b.txt", "c.txt"])
        fixture.select(["a.txt", "Sources"])
        fixture.window.makeFirstResponder(fixture.outlineView)

        fixture.outlineView.keyDown(with: KeyEvents.delete(modifiers: .command, window: fixture.window))
        await finishOperation(fixture)

        #expect(fixture.prompter.trashConfirmations.isEmpty)
        #expect(!exists("a.txt", in: fixture))
        #expect(!exists("Sources", in: fixture))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: fixture.trashDirectory.path(percentEncoded: false))
        #expect(Set(trashed) == ["a.txt", "Sources"])
        await fixture.notifyChange(["a.txt", "Sources"])
        #expect(fixture.rowPaths == ["c.txt"])
    }

    /// 未保存の変更がある開いている文書にかかるときだけ確かめる。キャンセルなら何もしない。
    /// 入れた後も文書は閉じない（監視の経路で「ディスク上にない」になる。T13）
    @Test func trashAsksOnlyForUnsavedOpenDocuments() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["Sources/a.txt", "b.txt"])
        let documents = fixture.session.documents
        let document = documents.open(path("Sources/a.txt"), presentation: .pinned)
        await documents.waitForPendingLoads()
        try #require(document.textDocument).buffer.replaceCharacters(in: 0..<0, with: "x")
        fixture.select(["Sources", "b.txt"])
        fixture.prompter.confirmsMoveToTrash = false
        fixture.prompter.onConfirmMoveToTrash = {
            // 確かめている間は、ほかのファイル操作を始めない
            #expect(!fixture.controller.validateMenuItem(self.menuItem(#selector(FileNavigatorViewController.duplicateFileItems(_:)))))
        }

        fixture.controller.moveFileItemsToTrash(nil)
        await finishOperation(fixture)

        // 項目は表示順
        #expect(fixture.prompter.trashConfirmations == [.init(itemNames: ["b.txt", "Sources"], unsavedDocumentNames: ["a.txt"])])
        #expect(exists("Sources/a.txt", in: fixture))
        #expect(exists("b.txt", in: fixture))

        fixture.prompter.confirmsMoveToTrash = true
        fixture.controller.moveFileItemsToTrash(nil)
        await finishOperation(fixture)

        #expect(fixture.prompter.trashConfirmations.count == 2)
        #expect(!exists("Sources", in: fixture))
        #expect(!exists("b.txt", in: fixture))
        #expect(documents.documents.map(\.path) == [path("Sources/a.txt")])
        #expect(document.hasUnsavedChanges)
    }

    /// 保存済みの文書だけなら確かめない
    @Test func trashDoesNotAskForSavedOpenDocuments() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt"])
        fixture.session.documents.open(path("a.txt"), presentation: .pinned)
        await fixture.session.documents.waitForPendingLoads()
        fixture.select(["a.txt"])

        fixture.controller.moveFileItemsToTrash(nil)
        await finishOperation(fixture)

        #expect(fixture.prompter.trashConfirmations.isEmpty)
        #expect(!exists("a.txt", in: fixture))
    }

    /// 項目ごとに移し、失敗したら知らせて残りをやめる
    @Test func trashFailureIsReportedAndStopsTheRest() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        fixture.select(["a.txt", "b.txt"])
        try FileManager.default.removeItem(at: fixture.folder.appending(path: "a.txt"))

        fixture.controller.moveFileItemsToTrash(nil)
        await finishOperation(fixture)

        #expect(fixture.prompter.failures == [ErrorPresenter.content(
            forFileOperation: .moveToTrash, name: "a.txt", error: WorkspaceError.itemNotFound(path("a.txt"))
        )])
        #expect(exists("b.txt", in: fixture))
    }

    // MARK: - メニューの有効・無効

    @Test func fileOperationCommandsFollowTheTargets() async throws {
        defer { tearDown() }
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        let create = [#selector(FileNavigatorViewController.createFile(_:)), #selector(FileNavigatorViewController.createFolder(_:))]
        let targeted = [#selector(FileNavigatorViewController.duplicateFileItems(_:)), #selector(FileNavigatorViewController.moveFileItemsToTrash(_:))]
        let rename = #selector(FileNavigatorViewController.renameFileItem(_:))

        for action in create {
            #expect(fixture.controller.validateMenuItem(menuItem(action)), "\(action)")
        }
        for action in targeted + [rename] {
            #expect(!fixture.controller.validateMenuItem(menuItem(action)), "\(action)")
        }
        fixture.select(["a.txt", "b.txt"])
        for action in create + targeted {
            #expect(fixture.controller.validateMenuItem(menuItem(action)), "\(action)")
        }
        #expect(!fixture.controller.validateMenuItem(menuItem(rename)))
    }

    // MARK: - 開いている文書（FT-02）

    /// 名前を変えたタブは同じエディタのまま、名前に合わせてハイライトの言語が変わる（T17）
    @Test func renamedTabKeepsTheEditorAndFollowsTheLanguage() async throws {
        let fixture = try EditorTabsFixture(files: ["a.swift": Data("let a = 1\n".utf8)], in: temporaryDirectory)
        defer { fixture.tearDown() }
        let document = await fixture.open("a.swift", .pinned)
        let controller = try fixture.controller(for: document)
        let highlight = try #require(controller.highlightController)
        #expect(highlight.language == .swift)

        _ = try await fixture.session.renameItem(at: path("a.swift"), to: "a.json")
        await fixture.settle()

        #expect(try fixture.controller(for: document) === controller)
        #expect(fixture.tabNames == ["a.json"])
        #expect(controller.highlightController?.language == .json)
    }

    /// 名前を変えたフォルダの展開状態と、その中のタブは、新しいパスで保存される（WS-05）
    @Test func renamedPathsAreSavedInTheWindowState() async throws {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileNavigatorFixture.create("Sources/a.txt", in: url)
        let folder = try WorkspaceFolder(resolving: url)
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        let controller = WorkspaceWindowController(
            session: WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url)),
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            fileCommands: FileCommandEnvironment(pasteboard: .withUniqueName()) { _ in }
        )
        await controller.prepare()
        let session = controller.session
        session.fileTree.loadRoot()
        await session.fileTree.waitForPendingLoads()
        session.fileTree.expand(try #require(session.fileTree.node(at: path("Sources"))))
        session.documents.open(path("Sources/a.txt"), presentation: .pinned)
        await session.documents.waitForPendingLoads()

        _ = try await session.renameItem(at: path("Sources"), to: "Lib")
        controller.window?.close()
        session.close()
        await controller.stateKeeper.flush()

        let saved = await StateFile<WindowState>(url: storage.workspaceDirectoryURL(for: folder.workspaceID)
            .appending(path: "window-state.json", directoryHint: .notDirectory)).load().value
        #expect(saved.fileTree.expandedPaths == [path("Lib")])
        #expect(saved.openDocuments.tabs.map(\.path) == [path("Lib/a.txt")])
    }
}

/// ファイル操作の失敗の文言（T14。設計書 9 章）
@MainActor
struct FileOperationErrorContentTests {
    private func content(_ operation: FileOperationKind, name: String = "a.txt", _ error: WorkspaceError) -> ErrorPresenter.Content {
        ErrorPresenter.content(forFileOperation: operation, name: name, error: error)
    }

    // 期待する文字列は、アプリと同じ引数つきのキーで引く（テストのホストの言語に従う）
    @Test func titleNamesTheOperationAndTheItem() {
        let path = WorkspacePath("a.txt")!
        let name = "a.txt"
        let folder = "Sources"
        #expect(content(.rename, .itemNotFound(path)).message == String(localized: "“\(name)” couldn’t be renamed."))
        #expect(content(.duplicate, .itemNotFound(path)).message == String(localized: "“\(name)” couldn’t be duplicated."))
        #expect(content(.moveToTrash, .itemNotFound(path)).message == String(localized: "“\(name)” couldn’t be moved to the Trash."))
        #expect(content(.createFile, name: folder, .itemNotFound(path)).message == String(localized: "The file couldn’t be created in “\(folder)”."))
        #expect(content(.createFolder, name: folder, .itemNotFound(path)).message == String(localized: "The folder couldn’t be created in “\(folder)”."))
        #expect(content(.rename, .itemNotFound(path)).message.contains(name))
    }

    @Test func detailExplainsTheReason() {
        let path = WorkspacePath("b.txt")!
        let existing = "b.txt"
        let taken = String(localized: "The name “\(existing)” is already taken. Choose a different name.")
        #expect(content(.rename, .invalidName(.alreadyExists("b.txt"))).informativeText == taken)
        #expect(content(.rename, .itemExists(path)).informativeText == taken)
        #expect(content(.rename, .invalidName(.invalidCharacter)).informativeText == String(localized: "The name can’t contain “/”."))
        #expect(content(.rename, .invalidName(.tooLong)).informativeText == String(localized: "The name is too long."))
        #expect(content(.moveToTrash, .trashUnavailable(path)).informativeText == String(localized: "The volume doesn’t support the Trash."))
        #expect(content(.duplicate, .fileSystemFailed(path, errno: ENOSPC)).informativeText == String(localized: "There isn’t enough space on the disk."))
        #expect(content(.duplicate, .fileSystemFailed(path, errno: EIO)).informativeText
            == String(localized: "A file system error occurred while changing the item."))
        #expect(!content(.rename, .invalidName(.empty)).informativeText.isEmpty)
        #expect(!content(.rename, .invalidName(.reserved)).informativeText.isEmpty)
    }

    /// 未保存の変更がある項目をゴミ箱に入れる確認。「ゴミ箱に入れる」が既定、「キャンセル」が Esc
    @Test func moveToTrashAlertHasTheDefaultAndCancelButtons() {
        let alert = FileOperationAlert.makeMoveToTrashAlert(itemNames: ["Sources"], unsavedDocumentNames: ["a.txt"])
        #expect(alert.messageText == FileOperationStrings.moveToTrashQuestion(itemNames: ["Sources"]))
        #expect(alert.informativeText == FileOperationStrings.unsavedChangesInTrash(documentNames: ["a.txt"]))
        #expect(alert.buttons.map(\.title) == [FileCommandTitles.moveToTrash, String(localized: "Cancel")])
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].keyEquivalent == "\u{1b}")
        #expect(FileOperationStrings.moveToTrashQuestion(itemNames: ["a", "b"]) != FileOperationStrings.moveToTrashQuestion(itemNames: ["a"]))
    }
}
