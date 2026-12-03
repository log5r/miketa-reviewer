import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 文書ごとのアンドゥ、タブの未保存の印と閉じるボタン、保存の失敗の文言（T12。仕様 ED-01、NFR-05。設計書 2.3、8.1）。
/// 画面には出さない
@MainActor
final class EditorUndoAndEditedMarkTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "EditorUndoAndEditedMarkTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    private func makeFixture(_ files: [String: String]) throws -> EditorTabsFixture {
        let fixture = try EditorTabsFixture(files: files.mapValues { Data($0.utf8) }, in: temporaryDirectory)
        fixtures.append(fixture)
        return fixture
    }

    // MARK: - 文書ごとのアンドゥ

    /// エディタは文書の UndoManager を使い、タブを切り替えても履歴が文書ごとに分かれて保たれる。
    /// アンドゥで開いた時点に戻ると未保存が消える
    @Test func eachTabHasItsOwnUndoHistory() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a\n", "b.txt": "b\n"])
        let a = await fixture.open("a.txt", .pinned)
        let b = await fixture.open("b.txt", .pinned)
        fixture.documents.select(a)
        await fixture.settle()
        let aText = try #require(fixture.controller(for: a).editor?.textView)
        let aDocument = try #require(a.textDocument)
        #expect(aText.undoManager === aDocument.undoManager)

        aText.insertText("1", replacementRange: NSRange(location: 0, length: 0))
        aText.breakUndoCoalescing()
        #expect(a.hasUnsavedChanges)

        fixture.documents.select(b)
        await fixture.settle()
        let bText = try #require(fixture.controller(for: b).editor?.textView)
        let bDocument = try #require(b.textDocument)
        #expect(bText.undoManager === bDocument.undoManager)
        #expect(bDocument.undoManager !== aDocument.undoManager)
        bText.insertText("2", replacementRange: NSRange(location: 0, length: 0))
        #expect(b.hasUnsavedChanges)

        // b のアンドゥは a に及ばない
        bDocument.undoManager.undo()
        #expect(bText.string == "b\n")
        #expect(!b.hasUnsavedChanges)
        #expect(aText.string == "1a\n")

        fixture.documents.select(a)
        await fixture.settle()
        #expect(aDocument.undoManager.canUndo)
        aDocument.undoManager.undo()
        #expect(aText.string == "a\n")
        #expect(!a.hasUnsavedChanges)
    }

    /// 保存の写しを取るときに、エディタの入力のまとめを切る（保存の後に打った文字が保存の前の単位に入らない）
    @Test func savingBreaksTypingCoalescing() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a\n"])
        let a = await fixture.open("a.txt", .pinned)
        let textView = try #require(fixture.controller(for: a).editor?.textView)
        let document = try #require(a.textDocument)
        // イベントの区切り（アンドゥのグループ）を明示する。テストではイベントのループが回らない
        let undoManager = document.undoManager
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        textView.insertText("1", replacementRange: NSRange(location: 0, length: 0))
        undoManager.endUndoGrouping()
        #expect(await fixture.documents.save(a, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(!a.hasUnsavedChanges)
        // 保存の後に続けて打つ。まとめが切れていれば、新しいアンドゥの単位になる
        // （切れていなければ、打った文字は前の単位に入り、このグループは空になる）
        undoManager.beginUndoGrouping()
        textView.insertText("2", replacementRange: NSRange(location: 1, length: 0))
        undoManager.endUndoGrouping()
        #expect(a.hasUnsavedChanges)
        document.undoManager.undo()
        #expect(textView.string == "1a\n")
        #expect(!a.hasUnsavedChanges)
    }

    /// シンタックスハイライトの適用（属性だけの変化。T17）は、未保存の状態、変更の回数、本文の版、アンドゥの履歴を変えない。
    /// 編集の後に塗り直しても、アンドゥで開いた時点に戻れば未保存が消える
    @Test func highlightingDoesNotTouchUnsavedStateOrUndo() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.swift": "import Foundation\nlet greeting = \"hello\"\n"])
        let a = await fixture.open("a.swift", .pinned)
        let controller = try fixture.controller(for: a)
        let highlight = try #require(controller.highlightController)
        let document = try #require(a.textDocument)
        let textView = try #require(controller.editor?.textView)
        let revision = document.contentRevision
        await highlight.waitUntilIdle()

        #expect(!a.hasUnsavedChanges)
        #expect(document.changeCount == 0)
        #expect(document.contentRevision == revision)
        #expect(!document.undoManager.canUndo)

        let undoManager = document.undoManager
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        textView.insertText("// ", replacementRange: NSRange(location: 0, length: 0))
        undoManager.endUndoGrouping()
        await highlight.waitUntilIdle()
        #expect(a.hasUnsavedChanges)
        #expect(document.changeCount == 1)

        undoManager.undo()
        await highlight.waitUntilIdle()
        #expect(textView.string.hasPrefix("import"))
        #expect(!a.hasUnsavedChanges)
        #expect(document.changeCount == 0)
    }

    // MARK: - タブの印と閉じるボタン（設計書 2.3）

    /// 未保存のタブには点が出て、VoiceOver には「編集済み」が添えられる。閉じるボタンはポインタが乗るまで隠れる
    @Test func unsavedTabShowsEditedMark() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a\n"])
        let a = await fixture.open("a.txt", .pinned)
        let tab = try #require(fixture.tabs.tabBar.tabView(for: ObjectIdentifier(a)))
        #expect(!tab.item.isEdited)
        #expect(tab.editedMarkView.isHidden)
        #expect(tab.closeButton.isHidden)
        #expect(tab.accessibilityLabel() == "a.txt")

        a.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "x")
        try await waitUntil { tab.item.isEdited }

        #expect(!tab.editedMarkView.isHidden)
        #expect(tab.closeButton.isHidden)
        #expect(tab.accessibilityLabel() == String(localized: "\("a.txt"), Edited"))
        // 閉じるボタンと印は VoiceOver の要素にしない
        #expect(tab.accessibilityChildren()?.isEmpty == true)
        #expect(!tab.closeButton.isAccessibilityElement())
    }

    /// 閉じるボタンとカスタムアクション「タブを閉じる」は、モデルを直接変えずに閉じる流れへ渡す
    @Test func closeButtonAndCustomActionRequestClosing() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.txt": "a\n"])
        let a = await fixture.open("a.txt", .pinned)
        var requested: [OpenDocument] = []
        fixture.tabs.onCloseRequest = { requested.append($0) }
        let tab = try #require(fixture.tabs.tabBar.tabView(for: ObjectIdentifier(a)))

        tab.closeButton.performClick(nil)
        let action = try #require(tab.accessibilityCustomActions()?.first)
        #expect(action.name == CloseCommandTitles.closeTab)
        #expect(action.handler?() == true)

        #expect(requested.count == 2)
        #expect(requested.allSatisfy { $0 === a })
        #expect(fixture.documents.documents.count == 1)
    }

    // MARK: - 保存の失敗の文言（設計書 9 章）

    @Test func saveFailureContent() {
        #expect(ErrorPresenter.content(forSaving: "a.txt", result: .saved) == nil)
        #expect(ErrorPresenter.content(forSaving: "a.txt", result: .cancelled) == nil)
        let path = WorkspacePath("a.txt")!
        let results: [DocumentSaveResult] = [
            .conflict, .missing, .unrepresentableCharacters, .failed(.permissionDenied(path)),
            .failed(.fileSystemFailed(path, errno: ENOSPC)), .failed(.fileSystemFailed(path, errno: EROFS)),
            .failed(.notARegularFile(path)), .failed(.fileSystemFailed(path, errno: EIO)),
        ]
        let contents = results.compactMap { ErrorPresenter.content(forSaving: "a.txt", result: $0) }
        #expect(contents.count == results.count)
        #expect(contents.allSatisfy { $0.message == String(localized: "“\("a.txt")” couldn’t be saved.") })
        // 理由は結果ごとに違い、どれも「変更はエディタに残っている」と添える
        #expect(Set(contents.map(\.informativeText)).count == results.count)
        let kept = String(localized: "Your changes are still in the editor.")
        #expect(contents.allSatisfy { $0.informativeText.hasSuffix(kept) })
    }
}
