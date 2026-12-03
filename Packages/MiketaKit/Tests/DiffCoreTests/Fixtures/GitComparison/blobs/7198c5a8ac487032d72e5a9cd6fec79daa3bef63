import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// クイックオープン（仕様 NAV-01。設計書 2.3、2.5）。パネルは画面に出さず、検索フィールドの delegate とキーの処理を直接呼ぶ。
@MainActor
final class QuickOpenTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "QuickOpenTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// `files` を置いたワークスペースと、作り終えた索引
    private func makeFixture(_ files: [String]) async throws -> EditorTabsFixture {
        let fixture = try EditorTabsFixture(files: Dictionary(uniqueKeysWithValues: files.map { ($0, Data("\($0)\n".utf8)) }), in: temporaryDirectory)
        fixtures.append(fixture)
        fixture.session.fileIndex.build()
        await fixture.session.fileIndex.waitUntilSettled()
        return fixture
    }

    /// 検索フィールドに入力したのと同じく探し、終わるまで待つ
    private func type(_ text: String, into controller: QuickOpenPanelController) async {
        controller.searchField.stringValue = text
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.searchField))
        await controller.waitForPendingSearch()
    }

    /// 検索フィールドのキー（フィールドエディタからの命令）
    @discardableResult
    private func press(_ selector: Selector, in controller: QuickOpenPanelController, textView: NSTextView = NSTextView()) -> Bool {
        controller.control(controller.searchField, textView: textView, doCommandBy: selector)
    }

    // MARK: - メニュー（NFR-08）

    @Test func fileMenuHasOpenQuicklyWithShiftCommandO() throws {
        let menu = MainMenuBuilder(appName: "MiketaReviewer").build().menu
        let fileMenu = try #require(menu.items[1].submenu)
        let item = try #require(fileMenu.items.first { $0.action == #selector(WorkspaceWindowController.showQuickOpen(_:)) })
        #expect(item.title == QuickOpenStrings.menuTitle)
        #expect(item.keyEquivalent == "o")
        #expect(item.keyEquivalentModifierMask == [.command, .shift])
        #expect(item.target == nil)
        // ファイル > 開く…、最近使った項目を開く の次（Xcode と同じ並び）
        let index = try #require(fileMenu.items.firstIndex(of: item))
        #expect(fileMenu.items[index - 1].submenu != nil)
    }

    // MARK: - 検索

    @Test func typingShowsRankedMatchesWithHighlights() async throws {
        let fixture = try await makeFixture(["Sources/QuickTarget.swift", "Sources/Other.swift", "qt/readme.md"])
        let controller = QuickOpenPanelController(session: fixture.session)
        defer { tearDown() }

        await type("qtarg", into: controller)

        #expect(controller.results.map(\.path) == [path("Sources/QuickTarget.swift")])
        #expect(controller.tableView.numberOfRows == 1)
        #expect(controller.tableView.selectedRow == 0)
        let cell = try #require(controller.tableView(controller.tableView, viewFor: nil, row: 0) as? QuickOpenResultCellView)
        #expect(cell.displayedName.string == "QuickTarget.swift")
        #expect(cell.displayedPath.string == "Sources")
        #expect(cell.accessibilityLabel() == QuickOpenStrings.resultLabel(name: "QuickTarget.swift", directory: "Sources"))
        // 一致した文字（Q と Targ）を太字にする
        let boldFont = cell.displayedName.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let plainFont = cell.displayedName.attribute(.font, at: 1, effectiveRange: nil) as? NSFont
        #expect(boldFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        #expect(plainFont?.fontDescriptor.symbolicTraits.contains(.bold) == false)
        let rowView = controller.tableView(controller.tableView, rowViewForRow: 0)
        #expect(rowView?.accessibilityIdentifier() == "quick-open-result:Sources/QuickTarget.swift")
    }

    @Test func emptyQueryShowsNothing() async throws {
        let fixture = try await makeFixture(["a.txt"])
        let controller = QuickOpenPanelController(session: fixture.session)
        defer { tearDown() }

        await type("a", into: controller)
        #expect(controller.results.count == 1)
        await type("  ", into: controller)
        #expect(controller.results.isEmpty)
        #expect(controller.tableView.numberOfRows == 0)
    }

    /// 前の検索はキャンセルし、古い結果を表示しない
    @Test func newerQueryWinsOverOlderSearch() async throws {
        let fixture = try await makeFixture(["alpha.txt", "zeta.zz"])
        let controller = QuickOpenPanelController(session: fixture.session)
        defer { tearDown() }

        controller.updateQuery("a")
        controller.updateQuery("zz")
        await controller.waitForPendingSearch()
        // 古い検索が後から終わっても写さない
        try await Task.sleep(for: .milliseconds(50))

        #expect(controller.query == "zz")
        #expect(controller.results.map(\.path) == [path("zeta.zz")])
    }

    // MARK: - キーボード

    @Test func arrowKeysMoveTheSelectionAndReturnOpensAPinnedTab() async throws {
        let fixture = try await makeFixture(["note1.txt", "note2.txt", "note3.txt"])
        let controller = QuickOpenPanelController(session: fixture.session)
        defer { tearDown() }
        await type("note", into: controller)
        #expect(controller.results.count == 3)
        #expect(controller.tableView.selectedRow == 0)

        #expect(press(#selector(NSResponder.moveDown(_:)), in: controller))
        #expect(press(#selector(NSResponder.moveDown(_:)), in: controller))
        #expect(press(#selector(NSResponder.moveDown(_:)), in: controller))
        #expect(controller.tableView.selectedRow == 2)   // 端で止まる
        #expect(press(#selector(NSResponder.moveUp(_:)), in: controller))
        #expect(controller.tableView.selectedRow == 1)
        let chosen = try #require(controller.selectedResult)

        #expect(press(#selector(NSResponder.insertNewline(_:)), in: controller))
        await fixture.settle()

        let document = try #require(fixture.documents.selected)
        #expect(document.path == chosen.path)
        #expect(document.isPreview == false)
        #expect(fixture.documents.editorFocusRequest?.document === document)
        #expect(!controller.isShown)
    }

    @Test func otherCommandsAreLeftToTheField() async throws {
        let fixture = try await makeFixture(["a.txt"])
        let controller = QuickOpenPanelController(session: fixture.session)
        defer { tearDown() }
        #expect(!press(#selector(NSResponder.moveLeft(_:)), in: controller))
        #expect(!press(#selector(NSResponder.deleteBackward(_:)), in: controller))
    }

    /// 日本語 IME の変換中の Return と Esc は、変換の確定・取り消しとして IME に任せる（パネルは開かず、閉じない）
    @Test func keysDuringIMECompositionAreLeftToTheInputMethod() async throws {
        let fixture = try await makeFixture(["かな.txt"])
        let controller = QuickOpenPanelController(session: fixture.session)
        defer { tearDown() }
        await type("かな", into: controller)
        #expect(controller.results.count == 1)

        let composing = NSTextView()
        composing.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(composing.hasMarkedText())
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)),
                         #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:))] {
            #expect(!press(selector, in: controller, textView: composing))
        }
        #expect(fixture.documents.documents.isEmpty)
    }

    // MARK: - 開いた後のフォーカス（設計書 2.5）

    @Test func openingFromQuickOpenFocusesTheEditor() async throws {
        let fixture = try await makeFixture(["a.txt", "b.txt"])
        defer { tearDown() }

        // ツリーからの開き方ではフォーカスを動かさない
        fixture.session.requestOpen(FileOpenRequest(path: path("a.txt"), presentation: .pinned))
        await fixture.settle()
        let first = try fixture.controller(for: try #require(fixture.documents.selected))
        #expect(fixture.window.firstResponder !== first.editor?.textView)

        fixture.session.requestOpen(FileOpenRequest(path: path("b.txt"), presentation: .pinned, movesFocusToEditor: true))
        await fixture.settle()
        let second = try fixture.controller(for: try #require(fixture.documents.selected))
        #expect(second.wantsContentFocus == false)
        #expect(fixture.window.firstResponder === second.editor?.textView)
    }
}
