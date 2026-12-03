import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// ファイル内の検索・置換と行へ移動（T19。仕様 ED-03、ED-10、設計書 2.3）。
///
/// システムの検索ペーストボードはユーザーのすべてのアプリで共有され、`NSTextFinder` に別のペーストボードを使わせる
/// API がない。検索バーを出すだけでも書き込まれる（同じ内容で `changeCount` が進む。macOS 27.2 で確認）ので、
/// ここでは検索バーを出さず、検索、置換、「選択部分を検索に使用」を実行しない（設計書 10.2）。
/// メニューの構成、標準の検証、置換と同じ編集の経路だけを確かめる。
@MainActor
final class FindAndJumpToLineTests {
    private let temporaryDirectory: URL
    private let storage: StateStorage
    private var fixtures: [EditorTabsFixture] = []
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "FindAndJumpToLineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() async {
        fixtures.forEach { $0.tearDown() }
        for controller in controllers {
            controller.window?.close()
            controller.session.close()
            await controller.stateKeeper.flush()
        }
    }

    private static func lines(_ count: Int, separator: String = "\n") -> String {
        (1...count).map { "let value\($0) = \($0)" }.joined(separator: separator)
    }

    private var editMenu: NSMenu {
        get throws { try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[2].submenu) }
    }

    private var findMenu: NSMenu {
        get throws {
            let editMenu = try editMenu
            return try #require(editMenu.items.first { $0.submenu?.title == String(localized: "Find") }?.submenu)
        }
    }

    private static func finderItem(_ action: NSTextFinder.Action) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "")
        item.tag = action.rawValue
        return item
    }

    /// レスポンダチェーンで `action` に応える最初の応答者（`NSApp.target(forAction:)` と同じ探し方。ウィンドウはキーでなくてよい）
    private static func responder(for action: Selector, in window: NSWindow) -> NSResponder? {
        var responder = window.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            responder = current.nextResponder
        }
        return nil
    }

    // MARK: - 検索のメニュー

    /// 編集 > 検索 の項目、並び、ショートカット、セレクタとタグは TextEdit と同じ
    @Test func findSubmenuMatchesTextEdit() throws {
        let menu = try findMenu
        let finder = #selector(NSResponder.performTextFinderAction(_:))
        let expected: [(title: String, action: Selector, tag: Int, key: String, modifiers: NSEvent.ModifierFlags)] = [
            (String(localized: "Find…"), finder, NSTextFinder.Action.showFindInterface.rawValue, "f", .command),
            (String(localized: "Find and Replace…"), finder, NSTextFinder.Action.showReplaceInterface.rawValue, "f", [.command, .option]),
            (String(localized: "Find Next"), finder, NSTextFinder.Action.nextMatch.rawValue, "g", .command),
            (String(localized: "Find Previous"), finder, NSTextFinder.Action.previousMatch.rawValue, "g", [.command, .shift]),
            (String(localized: "Use Selection for Find"), finder, NSTextFinder.Action.setSearchString.rawValue, "e", .command),
            (String(localized: "Jump to Selection"), #selector(NSResponder.centerSelectionInVisibleArea(_:)), 0, "j", .command),
            (String(localized: "Jump to Line…"), #selector(WorkspaceWindowController.jumpToLine(_:)), 0, "l", .command),
        ]
        #expect(menu.items.count == expected.count)
        for (item, entry) in zip(menu.items, expected) {
            #expect(item.title == entry.title)
            #expect(item.action == entry.action, "\(entry.title)")
            #expect(item.tag == entry.tag, "\(entry.title)")
            #expect(item.keyEquivalent == entry.key, "\(entry.title)")
            #expect(item.keyEquivalentModifierMask == entry.modifiers, "\(entry.title)")
            #expect(item.target == nil)
        }
        // タグは NSTextFinder.Action の値（TextEdit の値と同じ）
        #expect(menu.items.prefix(5).map(\.tag) == [1, 12, 2, 3, 7])
    }

    /// 「検索」は区切り線の後に置き、後ろには「スピーチ」だけが続く（TextEdit と同じ並び。設計書 2.1）
    @Test func findSubmenuFollowsASeparatorNearTheEndOfTheEditMenu() throws {
        let editMenu = try editMenu
        let find = try #require(editMenu.items.firstIndex { $0.submenu?.title == String(localized: "Find") })
        #expect(editMenu.items[find - 1].isSeparatorItem)
        #expect(editMenu.items[(find + 1)...].map(\.title) == [String(localized: "Speech")])
    }

    // MARK: - 検索バー

    @Test func editorUsesTheStandardFindBar() async throws {
        let fixture = try await EditorTestSupport.makeEditor("hello")
        #expect(fixture.textView.usesFindBar)
        #expect(fixture.textView.isIncrementalSearchingEnabled)
        // 検索バーは囲んでいるスクロールビュー（タブごとのエディタ）に出る
        #expect(fixture.textView.enclosingScrollView === fixture.editor)
        #expect(!fixture.editor.isFindBarVisible)
    }

    /// エディタが最初の応答者なら検索の項目はエディタに届き、有効・無効は NSTextView の標準の検証が決める
    @Test func findCommandsReachTheEditorAndUseStandardValidation() async throws {
        let fixture = try await EditorTestSupport.makeEditor("hello world")
        let action = #selector(NSResponder.performTextFinderAction(_:))
        let target = Self.responder(for: action, in: fixture.window)
        #expect(target === fixture.textView)

        let textView = fixture.textView
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(textView.validateMenuItem(Self.finderItem(.showFindInterface)))
        #expect(textView.validateMenuItem(Self.finderItem(.showReplaceInterface)))
        #expect(textView.validateMenuItem(Self.finderItem(.nextMatch)))
        #expect(textView.validateMenuItem(Self.finderItem(.previousMatch)))
        // 選択がなければ「選択部分を検索に使用」は無効
        #expect(!textView.validateMenuItem(Self.finderItem(.setSearchString)))
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        #expect(textView.validateMenuItem(Self.finderItem(.setSearchString)))
        // 編集できなければ置換は無効
        textView.isEditable = false
        #expect(!textView.validateMenuItem(Self.finderItem(.showReplaceInterface)))
        #expect(textView.validateMenuItem(Self.finderItem(.showFindInterface)))
        // 選択部分へジャンプもエディタが受ける
        #expect(Self.responder(for: #selector(NSResponder.centerSelectionInVisibleArea(_:)), in: fixture.window) === textView)
    }

    /// エディタがレスポンダチェーンになければ、検索の項目の受け手はなく無効になる
    @Test func findCommandsHaveNoTargetWithoutAnEditor() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSView()
        window.contentView = view
        window.makeFirstResponder(view)
        #expect(Self.responder(for: #selector(NSResponder.performTextFinderAction(_:)), in: window) == nil)
    }

    // MARK: - 置換（ED-10、ED-05）

    /// 検索バーの置換と同じ経路（`shouldChangeText(inRanges:replacementStrings:)`、後ろから `replaceCharacters`、
    /// `didChangeText`。macOS 27.2 で確認）で置き換えると、プレビューが固定になり、1 回のアンドゥで戻り、
    /// 触れていない改行コードは変わらない
    @Test func replacingLikeTheFindBarPinsThePreviewAndCanBeUndone() async throws {
        defer { fixtures.forEach { $0.tearDown() } }
        let fixture = try EditorTabsFixture(files: ["a.txt": Data("ab\r\nab\r\nab".utf8)], in: temporaryDirectory)
        fixtures.append(fixture)
        let document = await fixture.open("a.txt", .preview)
        #expect(document.isPreview)
        let textView = try #require(try fixture.controller(for: document).editor?.textView)
        let textDocument = try #require(textView.document)
        let undoManager = try #require(textView.undoManager)

        // 「すべてを置換」: b を X に
        let ranges = [NSRange(location: 1, length: 1), NSRange(location: 5, length: 1), NSRange(location: 9, length: 1)]
        #expect(textView.shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: ["X", "X", "X"]))
        for range in ranges.reversed() {
            textView.replaceCharacters(in: range, with: "X")
        }
        textView.didChangeText()

        #expect(textView.string == "aX\r\naX\r\naX")
        #expect(!document.isPreview)
        #expect(textDocument.lineIndex.lineEndingStatistics == LineIndex("aX\r\naX\r\naX").lineEndingStatistics)
        #expect(textDocument.newLineEnding == .crlf)

        undoManager.undo()
        #expect(textView.string == "ab\r\nab\r\nab")
        #expect(textDocument.lineIndex.lineCount == 3)
        undoManager.redo()
        #expect(textView.string == "aX\r\naX\r\naX")
    }

    // MARK: - 行へ移動の入力の解釈

    private struct ParseSample: Sendable, CustomTestStringConvertible {
        let text: String
        let lineCount: Int
        let expected: LineJumpTarget
        init(_ text: String, _ lineCount: Int, _ expected: LineJumpTarget) {
            self.text = text
            self.lineCount = lineCount
            self.expected = expected
        }
        var testDescription: String { "\(text.debugDescription) in \(lineCount) lines" }
    }

    private nonisolated static let parseSamples: [ParseSample] = [
        ParseSample("1", 10, .line(0)),
        ParseSample("10", 10, .line(9)),
        ParseSample("  7 \n", 10, .line(6)),
        ParseSample("007", 10, .line(6)),
        ParseSample("１２", 20, .line(11)),          // 全角の数字
        ParseSample("1", 1, .line(0)),
        ParseSample("", 10, .empty),
        ParseSample("   ", 10, .empty),
        ParseSample("0", 10, .outOfRange),
        ParseSample("11", 10, .outOfRange),
        ParseSample("99999999999999999999999", 10, .outOfRange),
        ParseSample("-1", 10, .invalid),
        ParseSample("+3", 10, .invalid),
        ParseSample("3.0", 10, .invalid),
        ParseSample("3:4", 10, .invalid),            // 「行:列」は仕様にない
        ParseSample("abc", 10, .invalid),
        ParseSample("1 2", 10, .invalid),
        ParseSample("٣", 10, .invalid),              // ASCII と全角以外の数字
    ]

    @Test(arguments: parseSamples)
    private func parsesLineNumbers(sample: ParseSample) {
        #expect(LineJumpTarget.parse(sample.text, lineCount: sample.lineCount) == sample.expected)
    }

    // MARK: - 行へ移動

    /// その行の先頭に挿入位置が置かれ、見える位置までスクロールする。CR、LF、CRLF、混在のどれでも行の数え方は LineIndex と同じ
    @Test(arguments: ["\n", "\r\n", "\r", "mixed"])
    func movingToALineSelectsItsStart(separator: String) async throws {
        let count = 2_000
        let text: String
        if separator == "mixed" {
            let separators = ["\n", "\r\n", "\r"]
            text = (1...count).map { "let value\($0) = \($0)" + separators[$0 % 3] }.joined()
        } else {
            text = Self.lines(count, separator: separator)
        }
        let fixture = try await EditorTestSupport.makeEditor(text)
        let textView = fixture.textView
        let lineIndex = fixture.document.lineIndex

        for line in [1_234, 2, 0, count - 1] {
            textView.moveInsertionPoint(toLine: line)
            let start = lineIndex.lineStart(line)
            #expect(textView.selectedRange() == NSRange(location: start, length: 0))
            #expect(textView.insertionPointLine == line)
            #expect(NSLocationInRange(start, textView.engine.visibleCharacterRange()))
            // 行の先頭の文字は、その行の最初の文字
            let prefix = "let value\(line + 1) ="
            #expect((textView.string as NSString).substring(with: NSRange(location: start, length: prefix.utf16.count)) == prefix)
        }
        // 範囲外は最初か最後の行に収める
        textView.moveInsertionPoint(toLine: count + 100)
        #expect(textView.insertionPointLine == lineIndex.lineCount - 1)
        textView.moveInsertionPoint(toLine: -3)
        #expect(textView.selectedRange() == NSRange(location: 0, length: 0))
    }

    /// 10 万行の文書で行へ移動しても、レイアウトするのは移動先の表示範囲の付近だけ（設計書 8.1、仕様 10.5）
    @Test func movingToALineDoesNotLayOutTheWholeDocument() async throws {
        let text = Self.lines(100_000)
        let fixture = try await EditorTestSupport.makeEditor(text, size: NSSize(width: 800, height: 600))
        let textView = fixture.textView
        let layoutManager = try #require(textView.layoutManager)
        layoutManager.backgroundLayoutEnabled = false
        let counter = LayoutCounter()
        layoutManager.delegate = counter
        fixture.draw()
        counter.reset()

        for line in [50_000, 99_999, 12_345, 75_000] {
            textView.moveInsertionPoint(toLine: line)
            fixture.draw()
            let start = fixture.document.lineIndex.lineStart(line)
            #expect(NSLocationInRange(start, textView.engine.visibleCharacterRange()))
            #expect(textView.selectedRange() == NSRange(location: start, length: 0))
        }
        #expect(counter.laidOutGlyphs < text.utf16.count / 50, "laid out \(counter.laidOutGlyphs) of \(text.utf16.count)")
    }

    // MARK: - 行へ移動のコマンド（ウィンドウの段で受ける）

    private func makeFolder(_ files: [String: Data]) throws -> WorkspaceFolder {
        let url = temporaryDirectory.appending(path: "Project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (file, data) in files {
            try EditorTabsFixture.write(data, to: file, in: url)
        }
        return try WorkspaceFolder(resolving: url)
    }

    private func openWindow(_ folder: WorkspaceFolder) async throws -> WorkspaceWindowController {
        let controller = WorkspaceWindowController(
            session: WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url)),
            folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings(),
            fileCommands: FileCommandEnvironment(pasteboard: .withUniqueName()) { _ in }
        )
        controllers.append(controller)
        await controller.prepare()
        _ = controller.window?.contentView
        return controller
    }

    /// タブを開いて読み終え、エディタの画面に写す
    private func open(_ path: String, in controller: WorkspaceWindowController) async throws -> DocumentViewController {
        let document = controller.session.documents.open(WorkspacePath(path)!, presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        controller.editorTabs.applyModelChanges()
        let documentController = try #require(controller.editorTabs.documentViewController(for: document))
        documentController.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        documentController.applyModelChanges()
        documentController.view.layoutSubtreeIfNeeded()
        return documentController
    }

    @Test func jumpToLineIsEnabledOnlyForAnEditor() async throws {
        let folder = try makeFolder([
            "a.txt": Data("one\r\ntwo\r\nthree".utf8),
            "image.png": Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0x0D]),
        ])
        let controller = try await openWindow(folder)
        let item = NSMenuItem(title: "", action: #selector(WorkspaceWindowController.jumpToLine(_:)), keyEquivalent: "")

        // タブがない
        #expect(!controller.validateMenuItem(item))
        #expect(controller.selectedEditorTextView == nil)

        // バイナリの案内
        _ = try await open("image.png", in: controller)
        #expect(!controller.validateMenuItem(item))

        // エディタ
        let text = try await open("a.txt", in: controller)
        #expect(controller.validateMenuItem(item))
        #expect(controller.selectedEditorTextView === text.editor?.textView)
        await tearDown()
    }

    /// 移動するとその行の先頭が選ばれ、エディタが最初の応答者になる（フォーカスがツリーにあっても）
    @Test func jumpingMovesTheInsertionPointAndFocusesTheEditor() async throws {
        let folder = try makeFolder(["a.txt": Data("one\r\ntwo\rthree\nfour".utf8)])
        let controller = try await openWindow(folder)
        let documentController = try await open("a.txt", in: controller)
        let textView = try #require(controller.selectedEditorTextView)
        let window = try #require(controller.window)
        // フォーカスはエディタの外
        window.makeFirstResponder(nil)
        #expect(window.firstResponder !== textView)

        controller.moveInsertionPoint(of: textView, toLine: 2)
        #expect(textView.selectedRange() == NSRange(location: 9, length: 0))
        #expect(window.firstResponder === textView)
        controller.moveInsertionPoint(of: textView, toLine: 3)
        #expect(textView.selectedRange() == NSRange(location: 15, length: 0))
        _ = documentController
        await tearDown()
    }

    // MARK: - 検索の項目をウィンドウの段で受ける（フォーカスがツリーにあるとき）

    /// ウィンドウの中のファイルツリー
    private func outlineView(in controller: WorkspaceWindowController) throws -> NSOutlineView {
        func find(_ view: NSView) -> NSOutlineView? {
            if let outline = view as? NSOutlineView { return outline }
            return view.subviews.lazy.compactMap(find).first
        }
        let contentView = try #require(controller.window?.contentView)
        contentView.layoutSubtreeIfNeeded()
        return try #require(find(contentView))
    }

    /// ツリーが最初の応答者のとき、検索の項目はウィンドウの段が受け、エディタの標準の検証に従う。
    /// 送るとエディタが最初の応答者になり、同じ項目がエディタに届く。検索ペーストボードに書かない「検索バーを隠す」で確かめる
    /// （検索バーを出すと同じ内容が書き戻されるため。設計書 10.2）
    @Test func findCommandsFromTheTreeGoToTheSelectedEditor() async throws {
        let folder = try makeFolder(["a.txt": Data("alpha beta".utf8)])
        let controller = try await openWindow(folder)
        _ = try await open("a.txt", in: controller)
        let textView = try #require(controller.selectedEditorTextView)
        let window = try #require(controller.window)
        let outline = try outlineView(in: controller)
        #expect(window.makeFirstResponder(outline))
        let action = #selector(NSResponder.performTextFinderAction(_:))
        // ツリーは応えないので、応答者チェーンの最後のウィンドウのコントローラが受ける
        #expect(Self.responder(for: action, in: window) === controller)

        // 有効・無効はエディタの標準の検証の結果
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(controller.validateMenuItem(Self.finderItem(.showFindInterface)))
        #expect(controller.validateMenuItem(Self.finderItem(.showReplaceInterface)))
        #expect(controller.validateMenuItem(Self.finderItem(.nextMatch)))
        #expect(!controller.validateMenuItem(Self.finderItem(.setSearchString)))
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        #expect(controller.validateMenuItem(Self.finderItem(.setSearchString)))
        // 「選択部分へジャンプ」はウィンドウの段では受けない（フォーカスのあるビューの選択が対象）
        #expect(!controller.responds(to: #selector(NSResponder.centerSelectionInVisibleArea(_:))))

        // 送ると、エディタが最初の応答者になってから同じ項目がエディタに届く
        let findPasteboardChangeCount = NSPasteboard(name: .find).changeCount
        controller.performTextFinderAction(Self.finderItem(.hideFindInterface))
        #expect(window.firstResponder === textView)
        #expect(!(textView.enclosingScrollView?.isFindBarVisible ?? true))
        #expect(NSPasteboard(name: .find).changeCount == findPasteboardChangeCount)

        // エディタが最初の応答者になったので、以後はエディタが先に受ける
        #expect(Self.responder(for: action, in: window) === textView)
        await tearDown()
    }

    /// 選択中のタブがエディタを出していなければ、ウィンドウの段の検索の項目は無効
    @Test func findCommandsAtTheWindowAreDisabledWithoutAnEditor() async throws {
        let folder = try makeFolder([
            "a.txt": Data("alpha".utf8),
            "image.png": Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0x0D]),
        ])
        let controller = try await openWindow(folder)
        let tags: [NSTextFinder.Action] = [.showFindInterface, .showReplaceInterface, .nextMatch, .previousMatch, .setSearchString]

        // タブがない
        #expect(tags.allSatisfy { !controller.validateMenuItem(Self.finderItem($0)) })
        // バイナリの案内
        _ = try await open("image.png", in: controller)
        #expect(controller.selectedEditorTextView == nil)
        #expect(tags.allSatisfy { !controller.validateMenuItem(Self.finderItem($0)) })
        // エディタ
        _ = try await open("a.txt", in: controller)
        #expect(controller.validateMenuItem(Self.finderItem(.showFindInterface)))
        await tearDown()
    }

    // MARK: - 行へ移動のシート

    @Test func sheetStartsWithTheCurrentLineAndAcceptsOnlyValidInput() {
        let sheet = LineJumpSheetController(lineCount: 120, currentLine: 41)
        #expect(sheet.field.stringValue == "42")
        #expect(sheet.chosenLine == 41)
        #expect(sheet.jumpButton.isEnabled)

        for (text, enabled) in [("", false), ("0", false), ("121", false), ("abc", false), ("3:1", false), ("120", true), (" 5 ", true)] {
            sheet.field.stringValue = text
            sheet.updateTarget()
            #expect(sheet.jumpButton.isEnabled == enabled, "\(text.debugDescription)")
        }
    }

    @Test func sheetUsesReturnAndEscapeAndHasAccessibilityLabels() throws {
        let sheet = LineJumpSheetController(lineCount: 3, currentLine: nil)
        #expect(sheet.field.stringValue.isEmpty)
        #expect(!sheet.jumpButton.isEnabled)
        #expect(sheet.jumpButton.keyEquivalent == "\r")
        #expect(sheet.cancelButton.keyEquivalent == "\u{1b}")
        #expect(sheet.jumpButton.title == String(localized: "Jump"))
        #expect(sheet.cancelButton.title == String(localized: "Cancel"))
        #expect(sheet.field.accessibilityLabel() == String(localized: "Line number"))
        #expect(sheet.field.accessibilityIdentifier() == LineJumpSheetController.fieldIdentifier)
        #expect(sheet.jumpButton.accessibilityIdentifier() == LineJumpSheetController.jumpButtonIdentifier)
        let window = try #require(sheet.window)
        #expect(window.accessibilityIdentifier() == LineJumpSheetController.windowIdentifier)
        #expect(window.initialFirstResponder === sheet.field)
    }

    @Test func sheetEndsWithTheChosenLineOrCancels() {
        let sheet = LineJumpSheetController(lineCount: 10, currentLine: 0)
        var responses: [NSApplication.ModalResponse] = []
        sheet.onEnd = { responses.append($0) }

        sheet.field.stringValue = "7"
        sheet.updateTarget()
        sheet.jump(nil)
        #expect(responses == [.OK])
        #expect(sheet.chosenLine == 6)

        sheet.cancel(nil)
        #expect(responses == [.OK, .cancel])
    }
}
