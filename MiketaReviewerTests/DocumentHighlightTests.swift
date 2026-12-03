import AppKit
import Foundation
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// タブのエディタの画面でのシンタックスハイライト（設計書 8.1）。持ち主と寿命、プレビュータブ、言語の決め方。
@MainActor
final class DocumentHighlightTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "DocumentHighlightTests-\(UUID().uuidString)", directoryHint: .isDirectory)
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

    private static let swift = "import Foundation\nlet greeting = \"hello\"\n"

    /// 言語はファイル名から決め、対応しない言語は塗らない
    @Test func languageComesFromTheFileName() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.swift": Self.swift, "b.json": "{\"k\": 1}", "c.txt": Self.swift])
        for (name, language) in [("a.swift", LanguageID.swift), ("b.json", .json)] {
            let document = await fixture.open(name, .pinned)
            let controller = try fixture.controller(for: document)
            let highlight = try #require(controller.highlightController)
            #expect(highlight.language == language)
            await highlight.waitUntilIdle()
            #expect(highlight.unpainted.isEmpty)
        }
        let text = await fixture.open("c.txt", .pinned)
        let controller = try fixture.controller(for: text)
        let highlight = try #require(controller.highlightController)
        #expect(highlight.language == nil)
        let textView = try #require(controller.editor?.textView)
        #expect(SyntaxHighlightTestSupport.hasColor(of: nil, "import", in: textView))
    }

    /// ハイライトの適用は利用者の編集ではないので、プレビュータブのままで、文字の変化も起きない
    @Test func paintingKeepsThePreview() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.swift": Self.swift])
        let document = await fixture.open("a.swift", .preview)
        let controller = try fixture.controller(for: document)
        let highlight = try #require(controller.highlightController)
        let textView = try #require(controller.editor?.textView)
        let counter = SyntaxHighlightTestSupport.EditCounter(try #require(textView.textStorage))
        await highlight.waitUntilIdle()
        #expect(SyntaxHighlightTestSupport.hasColor(of: .keyword, "import", in: textView))
        #expect(document.isPreview)
        #expect(counter.characterEdits == 0)
        #expect(textView.undoManager?.canUndo != true)
    }

    /// タブを切り替えても木と色を保つ。閉じたら止める
    @Test func switchingTabsKeepsTheTreeAndClosingStopsIt() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.swift": Self.swift, "b.swift": Self.swift])
        let a = await fixture.open("a.swift", .pinned)
        let aController = try fixture.controller(for: a)
        let aHighlight = try #require(aController.highlightController)
        await aHighlight.waitUntilIdle()
        let tree = try #require(aHighlight.tree)

        let b = await fixture.open("b.swift", .pinned)
        fixture.documents.select(a)
        await fixture.settle()
        #expect(aController.highlightController === aHighlight)
        #expect(aHighlight.tree?.text == tree.text)
        #expect(aHighlight.isTreeCurrent)
        #expect(aHighlight.phase == .idle)
        #expect(SyntaxHighlightTestSupport.hasColor(of: .keyword, "import", in: try #require(aController.editor?.textView)))

        let bHighlight = try #require(try fixture.controller(for: b).highlightController)
        fixture.documents.close(b)
        await fixture.settle()
        #expect(bHighlight.isStopped)
        #expect(!aHighlight.isStopped)
    }

    /// 名前が変わって言語が変わったら付け替える（T14 の名前変更は、購読している名前の変化で届く）
    @Test func applyingModelChangesKeepsTheLanguage() async throws {
        defer { tearDown() }
        let fixture = try makeFixture(["a.swift": Self.swift])
        let document = await fixture.open("a.swift", .pinned)
        let controller = try fixture.controller(for: document)
        let highlight = try #require(controller.highlightController)
        await highlight.waitUntilIdle()
        controller.applyModelChanges()
        #expect(controller.highlightController === highlight)
        #expect(highlight.phase == .idle)
        #expect(highlight.tree != nil)
    }
}
