import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// エディタの入力: 改行コード、自動インデント、Tab キー、ペースト（仕様 ED-02、ED-05。計画 8 章 E2）。
@MainActor
struct CodeTextViewInputTests {
    private let newline = #selector(NSResponder.insertNewline(_:))
    private let tab = #selector(NSResponder.insertTab(_:))

    /// 末尾にキャレットを置く範囲
    private func end(of fixture: EditorFixture) -> NSRange {
        NSRange(location: fixture.textView.string.utf16.count, length: 0)
    }

    // MARK: - 改行

    @Test func returnInsertsCRLFInACRLFDocument() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\r\nb")
        fixture.perform(newline, selecting: end(of: fixture))
        #expect(fixture.text == "a\r\nb\r\n")
        #expect(fixture.document.lineIndex == LineIndex(fixture.text))
        #expect(fixture.textView.selectedRange() == NSRange(location: 6, length: 0))
    }

    @Test(arguments: [
        ("a\rb", "a\rb\r"),                  // CR だけの文書
        ("a\nb", "a\nb\n"),                  // LF
        ("a", "a\n"),                        // 改行のない文書は LF
        ("1\r\n2\r\n3\n4", "1\r\n2\r\n3\n4\r\n"),  // 混在は多数派
        ("1\n2\r\n3", "1\n2\r\n3\n"),        // 同数なら LF
    ])
    func returnUsesTheDominantLineEnding(text: String, expected: String) async throws {
        let fixture = try await EditorTestSupport.makeEditor(text)
        fixture.perform(newline, selecting: end(of: fixture))
        #expect(fixture.text == expected)
    }

    /// キー操作の解釈（`interpretKeyEvents`）を通しても同じ改行が入る
    @Test func returnKeyEventGoesThroughTheSameCommand() async throws {
        let fixture = try await EditorTestSupport.makeEditor("    a\r\nb")
        fixture.textView.setSelectedRange(NSRange(location: 5, length: 0))
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: fixture.window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        fixture.textView.interpretKeyEvents([event])
        #expect(fixture.text == "    a\r\n    \r\nb")
    }

    @Test func returnKeepsTheIndentationOfTheCurrentLine() async throws {
        let fixture = try await EditorTestSupport.makeEditor("\t  func a() {\n")
        fixture.perform(newline, selecting: NSRange(location: 13, length: 0))
        #expect(fixture.text == "\t  func a() {\n\t  \n")
    }

    /// 挿入位置がインデントの途中なら、そこまでの空白だけを引き継ぐ
    @Test func returnInsideTheIndentationKeepsOnlyTheSpacesBeforeTheCaret() async throws {
        let fixture = try await EditorTestSupport.makeEditor("    a")
        fixture.perform(newline, selecting: NSRange(location: 2, length: 0))
        #expect(fixture.text == "  \n    a")
    }

    /// 選択を置き換えるときは、選択の始まりの行のインデントを引き継ぐ
    @Test func returnReplacingASelectionUsesTheIndentationOfTheFirstLine() async throws {
        let fixture = try await EditorTestSupport.makeEditor("    one\r\n        two\r\nthree")
        // 「one」から「two」までを選ぶ
        fixture.perform(newline, selecting: NSRange(location: 4, length: 16))
        #expect(fixture.text == "    \r\n    \r\nthree")
        #expect(fixture.document.lineIndex == LineIndex(fixture.text))
    }

    @Test func otherNewlineCommandsInsertTheSameLineEnding() async throws {
        let fixture = try await EditorTestSupport.makeEditor("  a\rb")
        fixture.perform(#selector(NSResponder.insertLineBreak(_:)), selecting: NSRange(location: 3, length: 0))
        #expect(fixture.text == "  a\r  \rb")
        fixture.perform(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), selecting: NSRange(location: 0, length: 0))
        #expect(fixture.text == "\r  a\r  \rb")
    }

    /// 入力された文字列（サービス、キーボードの入力など）に改行が含まれていても多数派にそろえる
    @Test func insertedTextWithLineBreaksIsNormalized() async throws {
        let fixture = try await EditorTestSupport.makeEditor("x\r\ny")
        fixture.textView.setSelectedRange(NSRange(location: 1, length: 0))
        fixture.textView.insertText("1\n2\r3", replacementRange: fixture.textView.selectedRange())
        #expect(fixture.text == "x1\r\n2\r\n3\r\ny")
    }

    // MARK: - Tab キー

    @Test func tabInsertsATabInATabIndentedDocument() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\n\tb\n\tc\n")
        #expect(fixture.document.indentation == .tabs)
        fixture.perform(tab, selecting: NSRange(location: 1, length: 0))
        #expect(fixture.text == "a\t\n\tb\n\tc\n")
    }

    /// スペースの文書では、判定した幅の次のインデント位置までスペースを入れる
    @Test func tabInsertsSpacesUpToTheNextIndentStop() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\n  b\n    c\n  d\n")
        #expect(fixture.document.indentation == .spaces(width: 2))
        fixture.perform(tab, selecting: NSRange(location: 0, length: 0))
        #expect(fixture.text.hasPrefix("  a\n"))
        fixture.perform(tab, selecting: NSRange(location: 3, length: 0))   // 「  a」の後（3 桁目）
        #expect(fixture.text.hasPrefix("  a \n"))
    }

    /// インデントの種類が判定できない文書は、設定のタブ幅のスペースを入れる
    @Test func tabUsesTheTabWidthSettingWhenIndentationIsUnknown() async throws {
        let settings = EditorTestSupport.makeSettings()
        settings.tabWidth = 3
        let fixture = try await EditorTestSupport.makeEditor("ab", settings: settings)
        #expect(fixture.document.indentation == nil)
        fixture.perform(tab, selecting: NSRange(location: 1, length: 0))
        #expect(fixture.text == "a  b")
    }

    /// タブの後の桁はタブ幅で数える
    @Test func columnAfterATabCountsTheTabWidth() {
        #expect(TextInputRules.column(of: "\tab", tabWidth: 4) == 6)
        #expect(TextInputRules.column(of: "a\t", tabWidth: 4) == 4)
        #expect(TextInputRules.column(of: "😀", tabWidth: 4) == 1)
        #expect(TextInputRules.tabInsertion(for: .spaces(width: 4), column: 6) == "  ")
        #expect(TextInputRules.tabInsertion(for: .tabs, column: 6) == "\t")
    }

    @Test func tabReplacesTheSelection() async throws {
        let fixture = try await EditorTestSupport.makeEditor("\tx\n\ty\nabc")
        fixture.perform(tab, selecting: NSRange(location: 6, length: 3))
        #expect(fixture.text == "\tx\n\ty\n\t")
    }

    // MARK: - ペーストとドロップ

    /// 改行が混在した文字列を貼っても、すべて多数派にそろう。アンドゥ 1 回で貼り付け全体が戻る
    @Test func pastedLineBreaksAreNormalizedAndUndoneAtOnce() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\r\nb\r\n")
        let delegate = UndoManagerProvidingDelegate()
        fixture.textView.delegate = delegate
        // 入力とペーストを別々のイベントとして扱う（実際のアプリでは UndoManager がイベントごとにまとめる）
        let undoManager = delegate.undoManager
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        fixture.textView.setSelectedRange(NSRange(location: 1, length: 0))
        fixture.textView.insertText("x", replacementRange: fixture.textView.selectedRange())
        undoManager.endUndoGrouping()
        #expect(fixture.text == "ax\r\nb\r\n")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.string], owner: nil)
        pasteboard.setString("1\n2\r3\r\n4", forType: .string)
        undoManager.beginUndoGrouping()
        #expect(fixture.textView.readSelection(from: pasteboard))
        undoManager.endUndoGrouping()
        #expect(fixture.text == "ax1\r\n2\r\n3\r\n4\r\nb\r\n")
        #expect(fixture.document.lineIndex == LineIndex(fixture.text))
        #expect(!fixture.document.lineEndingStatistics.isMixed)

        delegate.undoManager.undo()
        #expect(fixture.text == "ax\r\nb\r\n")
        #expect(fixture.document.lineIndex == LineIndex(fixture.text))
    }

    /// そろえる必要がない文字列はそのまま標準の処理に渡す
    @Test func pasteWithoutLineBreaksIsUnchanged() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\rb")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.string], owner: nil)
        pasteboard.setString("1\r2", forType: .string)
        fixture.textView.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(fixture.textView.readSelection(from: pasteboard))
        #expect(fixture.text == "a1\r2\rb")
    }

    /// プレーンテキストだけを受け付ける（リッチテキストやファイルのドロップは受け付けない）
    @Test func onlyPlainTextIsReadable() async throws {
        let fixture = try await EditorTestSupport.makeEditor("")
        #expect(fixture.textView.readablePasteboardTypes == [.string])
        #expect(fixture.textView.acceptableDragTypes == [.string])
    }

    @Test(arguments: [
        ("a\nb\rc\r\nd", LineEnding.crlf, "a\r\nb\r\nc\r\nd"),
        ("a\nb\rc\r\nd", LineEnding.lf, "a\nb\nc\nd"),
        ("a\nb\rc\r\nd", LineEnding.cr, "a\rb\rc\rd"),
        ("\r\r\n\n", LineEnding.lf, "\n\n\n"),
        ("end\r", LineEnding.crlf, "end\r\n"),
        ("日本語\n", LineEnding.crlf, "日本語\r\n"),
    ])
    func lineEndingNormalization(text: String, ending: LineEnding, expected: String) {
        #expect(TextInputRules.normalizingLineEndings(text, to: ending) == expected)
        #expect(TextInputRules.needsNormalization(text, to: ending) == (text != expected))
        #expect(!TextInputRules.needsNormalization(expected, to: ending))
    }

    // MARK: - IME

    /// 変換中の文字列（marked text）は textStorage に入り、行頭の表もそれに追従する。確定しても変換の文字列は変わらない
    @Test func markedTextIsCommittedUnchanged() async throws {
        let fixture = try await EditorTestSupport.makeEditor("    a\r\nb")
        let textView = fixture.textView
        textView.setSelectedRange(NSRange(location: 5, length: 0))
        textView.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(textView.hasMarkedText())
        #expect(fixture.text == "    aにほん\r\nb")
        #expect(fixture.document.lineIndex == LineIndex(fixture.text))

        textView.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!textView.hasMarkedText())
        #expect(fixture.text == "    a日本\r\nb")
        #expect(fixture.document.lineIndex == LineIndex(fixture.text))
    }

    // MARK: - メニューと重なるキー（T11、設計書 2.5）

    /// ⌘↓ は、メインメニューの「タブで開く」より先にエディタが受けて、文末へ移動する
    @Test func commandDownArrowMovesToTheEndBeforeTheMenuSeesIt() async throws {
        let fixture = try await EditorTestSupport.makeEditor("one\ntwo\nthree")
        fixture.textView.setSelectedRange(NSRange(location: 0, length: 0))
        let event = KeyEvents.downArrow(modifiers: .command, window: fixture.window)

        #expect(fixture.textView.performKeyEquivalent(with: event))
        #expect(fixture.textView.selectedRange() == NSRange(location: 13, length: 0))

        // ⇧⌘↓ と、最初の応答者でないときはメニューに任せる
        #expect(!fixture.textView.performKeyEquivalent(with: KeyEvents.downArrow(modifiers: [.command, .shift], window: fixture.window)))
        fixture.window.makeFirstResponder(nil)
        #expect(!fixture.textView.performKeyEquivalent(with: event))
    }

    // MARK: - 文書がないとき

    @Test func withoutADocumentTheStandardBehaviorIsUsed() {
        let textView = CodeTextView(settings: EditorTestSupport.makeSettings())
        textView.attach(nil)
        textView.doCommand(by: newline)
        textView.insertText("a\r\nb", replacementRange: textView.selectedRange())
        #expect(textView.string == "\na\r\nb")
    }
}
