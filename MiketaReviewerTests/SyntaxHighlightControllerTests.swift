import AppKit
import Foundation
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// エディタへのシンタックスハイライトの適用（設計書 8.1。仕様 ED-02、NFR-04、NFR-09）。
@MainActor
struct SyntaxHighlightControllerTests {
    private typealias Support = SyntaxHighlightTestSupport

    private static let source = """
        import Foundation

        /// Greets someone.
        func greet(name: String) -> Int {
            let count = 42
            print("hello", name)
            return count
        }

        """

    // MARK: - 開いたとき

    @Test func paintsTokensWhenOpened() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        #expect(Support.hasColor(of: .keyword, "import", in: textView))
        #expect(Support.hasColor(of: .documentationComment, "/// Greets", in: textView))
        #expect(Support.hasColor(of: .function, "greet", in: textView))
        #expect(Support.hasColor(of: .type, "String", in: textView))
        #expect(Support.hasColor(of: .number, "42", in: textView))
        #expect(Support.hasColor(of: .string, "\"hello\"", in: textView))
        #expect(Support.hasColor(of: nil, "(", in: textView))
        #expect(controller.unpainted.isEmpty)
        #expect(controller.isTreeCurrent)
    }

    /// 対応しない言語は塗らず、作業もしない
    @Test func unsupportedLanguageIsNotPainted() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source, language: nil)
        #expect(controller.phase == .idle)
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: nil, "import", in: fixture.textView))
        #expect(controller.tree == nil)
        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(controller.phase == .idle)
        #expect(controller.unpainted.isEmpty)
    }

    /// 表示範囲を先に塗り、残りは上限ずつ分けて塗る
    @Test func paintsTheVisibleRangeFirstInChunks() async throws {
        let text = String(repeating: Self.source, count: 200)  // 約 1,800 行
        let fixture = try await EditorTestSupport.makeEditor(text)
        fixture.editor.layoutSubtreeIfNeeded()
        // 中ほどへスクロールしてから始める
        let middle = (text as NSString).length / 2
        fixture.textView.scrollRangeToVisible(NSRange(location: middle, length: 0))
        let visible = try #require(Range(fixture.textView.engine.visibleCharacterRange()))
        #expect(visible.lowerBound > 0)

        var painted: [Range<Int>] = []
        let controller = SyntaxHighlightController(
            textView: fixture.textView, document: fixture.document, language: .swift
        )
        controller.maximumPaintLength = 4_096
        controller.didPaint = { painted.append($0) }
        await controller.waitUntilIdle()

        let first = try #require(painted.first)
        #expect(first.overlaps(visible))
        #expect(painted.count > 5)
        for range in painted { #expect(range.count <= 4_096) }
        // 2 つ目以降は、先頭から前の順（表示範囲を飛ばして、文書の終わりまで）
        let rest = Array(painted.dropFirst())
        #expect(rest.first?.lowerBound == 0)
        #expect(rest.last?.upperBound == (text as NSString).length)
        for (previous, next) in zip(rest, rest.dropFirst()) { #expect(previous.upperBound <= next.lowerBound) }
        var covered = IndexSet()
        for range in painted { covered.insert(integersIn: range) }
        #expect(covered == IndexSet(integersIn: 0..<(text as NSString).length))
    }

    // MARK: - 編集

    /// 編集すると、変わった範囲だけでなく、構文の変わった離れた行も塗り直す
    @Test func repaintsAfterEdits() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source + "// end */\nlet tail = 1\n")
        await controller.waitUntilIdle()
        let textView = fixture.textView
        #expect(Support.hasColor(of: .keyword, "return", in: textView))

        // `/*` を入れると、`*/` までがコメントになる
        let insertion = try #require(Support.offset(of: "func greet", in: textView.string))
        textView.insertText("/*", replacementRange: NSRange(location: insertion, length: 0))
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: .comment, "return", in: textView))
        #expect(Support.hasColor(of: .keyword, "let tail", in: textView))

        // 消すと元に戻る
        textView.insertText("", replacementRange: NSRange(location: insertion, length: 2))
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: .keyword, "return", in: textView))
        #expect(Support.hasColor(of: .function, "greet", in: textView))
        #expect(controller.unpainted.isEmpty)
        #expect(controller.tree?.text == textView.string)
    }

    /// 識別子の中の入力でも、その行のトークンの種別が変わる（`le` → `let`）
    @Test func repaintsTheEditedLine() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor("le x = 1\n")
        await controller.waitUntilIdle()
        let textView = fixture.textView
        #expect(!Support.hasColor(of: .keyword, "le", in: textView))
        textView.insertText("t", replacementRange: NSRange(location: 2, length: 0))
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: .keyword, "let", in: textView))
    }

    /// 編集から `TextEdit` への変換（UTF-16 の位置）。前の本文に当てると後の本文になる
    @Test func editsBecomeTextEdits() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a😀b\r\nあいう\n")
        let buffer = try #require(fixture.document.buffer as? TextStorageBuffer)
        let recorder = EditRecorder()
        buffer.editObserver = recorder
        let textView = fixture.textView
        var previous = textView.string

        func check(_ action: () -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
            recorder.edits = []
            action()
            let edit = recorder.edits.dropFirst().reduce(recorder.edits.first) { $0?.followed(by: $1) }
            guard let edit else {
                Issue.record("編集が届かなかった", sourceLocation: sourceLocation)
                return
            }
            var units = Array(previous.utf16)
            let current = Array(textView.string.utf16)
            units.replaceSubrange(edit.range, with: current[edit.newRange])
            #expect(units == current, sourceLocation: sourceLocation)
            previous = textView.string
        }

        check { textView.insertText("x", replacementRange: NSRange(location: 3, length: 0)) }   // 絵文字の後
        check { textView.insertText("", replacementRange: NSRange(location: 1, length: 2)) }   // 絵文字を消す
        check { textView.insertText("🎉🎉", replacementRange: NSRange(location: 0, length: 1)) }
        check { textView.doCommand(by: #selector(NSResponder.insertNewline(_:))) }             // CRLF が入る
        check {
            textView.setSelectedRange(NSRange(location: 7, length: 0))
            textView.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        check { textView.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        check {
            // 1 回の編集の中で 2 か所を変える
            let storage = textView.textStorage!
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: 0, length: 2), with: "AB")
            storage.replaceCharacters(in: NSRange(location: storage.length - 1, length: 1), with: "")
            storage.endEditing()
        }
        #expect(fixture.document.lineIndex == LineIndex(textView.string))
    }

    // MARK: - 古い結果を適用しない

    /// 増分パースを待つ間に続けて入力しても、古い本文の結果で塗らない（文書の版で照合する）
    @Test func staleParseResultsAreNotPainted() async throws {
        let highlighter = GatedHighlighter()
        let (fixture, controller) = try await Support.makeHighlightedEditor("let a = 1\nlet b = 2\n", highlighter: highlighter)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        controller.didPaint = { _ in
            #expect(controller.tree?.text == textView.string, "古い本文の木で塗った")
        }

        await highlighter.reparseGate.close()
        // 2 行目の先頭に `"` を入れると、後ろが文字列になる（この結果は古くなる）
        textView.insertText("\"", replacementRange: NSRange(location: 10, length: 0))
        await Support.waitUntil { controller.phase == .parsing }
        await Support.waitUntil { await highlighter.reparseGate.waitingCount == 1 }
        // 待っている間に消す
        textView.insertText("", replacementRange: NSRange(location: 10, length: 1))
        #expect(controller.phase == .parsing)   // パースはキャンセルしない（結果を受け入れて、続きを増分パースする）
        await highlighter.reparseGate.open()
        await controller.waitUntilIdle()

        #expect(Support.hasColor(of: .keyword, "let b", in: textView))
        #expect(Support.hasColor(of: .number, "2", in: textView))
        #expect(controller.isTreeCurrent)
        #expect(await highlighter.reparseGate.arrivals == 2)
    }

    /// 塗るクエリを待つ間の入力は、そのクエリをキャンセルし、結果を捨てる
    @Test func staleQueriesAreCancelledAndDiscarded() async throws {
        let highlighter = GatedHighlighter()
        let (fixture, controller) = try await Support.makeHighlightedEditor("let a = 1\nlet b = 2\n", highlighter: highlighter)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        var paintCount = 0
        controller.didPaint = { _ in
            paintCount += 1
            #expect(controller.tree?.text == textView.string, "古い本文の結果で塗った")
        }

        await highlighter.highlightsGate.close()
        textView.insertText("\"", replacementRange: NSRange(location: 10, length: 0))
        await Support.waitUntil { controller.phase == .painting }
        await Support.waitUntil { await highlighter.highlightsGate.waitingCount == 1 }
        textView.insertText("", replacementRange: NSRange(location: 10, length: 1))
        #expect(controller.phase != .painting)   // 前のクエリの作業はキャンセルした
        await Support.waitUntil { await highlighter.highlightsGate.waitingCount == 2 }
        await highlighter.highlightsGate.open()
        await controller.waitUntilIdle()
        // 古いクエリの結果が戻るのを待ってから確かめる
        try await Task.sleep(for: .milliseconds(50))

        #expect(paintCount >= 1)
        #expect(Support.hasColor(of: .keyword, "let b", in: textView))
        #expect(controller.unpainted.isEmpty)
    }

    /// 開いた直後の全体のパースを待つ間に入力しても、パースをやり直さない（大きな文書で塗れなくならない）
    @Test func typingDuringTheFirstParseDoesNotRestartIt() async throws {
        let highlighter = GatedHighlighter()
        await highlighter.parseGate.close()
        let (fixture, controller) = try await Support.makeHighlightedEditor("let a = 1\n", highlighter: highlighter)
        await Support.waitUntil { await highlighter.parseGate.waitingCount == 1 }
        fixture.textView.insertText("let b = 2\n", replacementRange: NSRange(location: 0, length: 0))
        fixture.textView.insertText("/", replacementRange: NSRange(location: 0, length: 0))
        await highlighter.parseGate.open()
        await controller.waitUntilIdle()
        #expect(await highlighter.parseGate.arrivals == 1)
        #expect(await highlighter.reparseGate.arrivals == 1)
        #expect(controller.tree?.text == fixture.textView.string)
        #expect(Support.hasColor(of: .keyword, "let a", in: fixture.textView))
    }

    // MARK: - 属性だけの変化

    /// ハイライトを当てても、文字の変化として扱われず、アンドゥの履歴、選択、スクロール位置が変わらない
    @Test func paintingDoesNotChangeUndoSelectionOrScroll() async throws {
        let text = String(repeating: Self.source, count: 100)
        let fixture = try await EditorTestSupport.makeEditor(text)
        let undo = UndoManagerProvidingDelegate()
        fixture.textView.delegate = undo
        fixture.editor.layoutSubtreeIfNeeded()
        let textView = fixture.textView
        textView.scrollRangeToVisible(NSRange(location: (text as NSString).length / 2, length: 0))
        textView.setSelectedRange(NSRange(location: 500, length: 7))
        fixture.editor.layoutSubtreeIfNeeded()
        let firstVisible = textView.engine.visibleCharacterRange().location
        /// 表示中の最初の行の、クリップビューの上端からの位置
        func firstLineOffset() -> CGFloat? {
            let line = fixture.document.lineIndex.line(containing: firstVisible)
            return textView.engine.lineFragmentRect(forLine: line).map { $0.minY - fixture.editor.contentView.bounds.minY }
        }
        let offset = try #require(firstLineOffset())
        let counter = Support.EditCounter(try #require(textView.textStorage))
        let lineIndex = fixture.document.lineIndex

        let controller = SyntaxHighlightController(textView: textView, document: fixture.document, language: .swift)
        controller.maximumPaintLength = 2_048
        await controller.waitUntilIdle()
        fixture.editor.layoutSubtreeIfNeeded()

        #expect(counter.attributeEdits > 0)
        #expect(counter.characterEdits == 0)              // bufferDidChange に届かない
        #expect(fixture.document.lineIndex == lineIndex)
        #expect(!undo.undoManager.canUndo)
        #expect(textView.selectedRange() == NSRange(location: 500, length: 7))
        // 表示中の行の位置が動かない
        #expect(textView.engine.visibleCharacterRange().location == firstVisible)
        #expect(firstLineOffset() == offset)
    }

    /// 色が今と同じなら textStorage に触れない。違う部分だけを書き換え、区間にない部分は本文の色に戻す
    @Test func onlyChangedColorsAreWritten() async throws {
        let fixture = try await EditorTestSupport.makeEditor("let a = 1 + 2")
        let engine = fixture.textView.engine
        let storage = try #require(fixture.textView.textStorage)
        let counter = Support.EditCounter(storage)
        let whole = NSRange(location: 0, length: storage.length)
        let pink = NSColor.systemPink
        let teal = NSColor.systemTeal

        engine.applyForegroundColors([(NSRange(location: 0, length: 3), pink), (NSRange(location: 8, length: 1), teal)], in: whole)
        #expect(counter.attributeEdits == 1)
        engine.applyForegroundColors([(NSRange(location: 0, length: 3), pink), (NSRange(location: 8, length: 1), teal)], in: whole)
        #expect(counter.attributeEdits == 1)

        // 後の区間が前の区間に重なれば、後の色が勝つ。区間にない 8 は本文の色に戻す
        engine.applyForegroundColors([(NSRange(location: 0, length: 3), pink), (NSRange(location: 2, length: 3), teal)], in: whole)
        #expect(counter.attributeEdits == 2)
        let colors = (0..<storage.length).map { storage.attribute(.foregroundColor, at: $0, effectiveRange: nil) as? NSColor }
        #expect(colors[0] === pink && colors[1] === pink)
        #expect(colors[2] === teal && colors[4] === teal)
        #expect(colors[5] == .textColor && colors[8] == .textColor)
        #expect(counter.characterEdits == 0)
    }

    // MARK: - 入力の色

    /// 文字列の中の入力は、塗り直しを待たずに文字列の色になる
    @Test func typingInsideAStringKeepsItsColor() async throws {
        let highlighter = GatedHighlighter()
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source, highlighter: highlighter)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        let inside = try #require(Support.offset(of: "hello", in: textView.string)) + 2
        await highlighter.reparseGate.close()
        textView.setSelectedRange(NSRange(location: inside, length: 0))
        textView.insertText("Z", replacementRange: textView.selectedRange())
        // まだ塗り直していない
        #expect(Support.color(at: inside, in: textView) === SyntaxTheme.standard.color(for: .string))
        // 行の先頭（直前が改行）では本文の色
        let lineStart = try #require(Support.offset(of: "    return", in: textView.string))
        textView.setSelectedRange(NSRange(location: lineStart, length: 0))
        #expect(textView.typingAttributes[.foregroundColor] as? NSColor == NSColor.textColor)
        await highlighter.reparseGate.open()
        await controller.waitUntilIdle()
    }

    // MARK: - IME

    /// 変換中は textStorage の属性を変えず、確定してから塗る。変換中の文字列はそのまま
    @Test func waitsForMarkedTextToBeCommitted() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        var paintedWhileMarked = 0
        controller.didPaint = { _ in if textView.hasMarkedText() { paintedWhileMarked += 1 } }
        // ドキュメントコメントの中で変換する
        let position = try #require(Support.offset(of: "someone", in: textView.string))

        textView.setSelectedRange(NSRange(location: position, length: 0))
        textView.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await Support.waitUntil { controller.isWaitingForMarkedText }
        textView.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await Support.waitUntil { controller.isWaitingForMarkedText }
        // 変換中は塗らず、変換の文字列と範囲はそのまま
        #expect(paintedWhileMarked == 0)
        #expect(controller.isTreeCurrent)          // パースは進めておく
        #expect(!controller.unpainted.isEmpty)
        #expect(textView.hasMarkedText())
        #expect(textView.markedRange() == NSRange(location: position, length: 3))
        #expect(textView.string.contains("にほんsomeone"))

        textView.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        await controller.waitUntilIdle()
        #expect(paintedWhileMarked == 0)
        #expect(!textView.hasMarkedText())
        #expect(!controller.isWaitingForMarkedText)
        #expect(controller.unpainted.isEmpty)
        #expect(textView.string.contains("日本someone"))
        #expect(Support.hasColor(of: .documentationComment, "日本", in: textView))
        #expect(Support.hasColor(of: .keyword, "let count", in: textView))
    }

    /// 確定せずに変換を終えた（unmarkText）ときも、保留した塗りを再開する
    @Test func resumesAfterUnmarkText() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.setMarkedText("// ", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await Support.waitUntil { controller.isWaitingForMarkedText }
        #expect(Support.hasColor(of: .keyword, "import", in: textView))
        textView.unmarkText()
        await controller.waitUntilIdle()
        #expect(!controller.isWaitingForMarkedText)
        #expect(Support.hasColor(of: .comment, "import", in: textView))
    }

    // MARK: - 外観

    /// 外観を切り替えると、塗り直さずに textStorage の色の値が変わる（動的な色）
    @Test func appearanceChangeChangesColorsWithoutRepainting() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        let offset = try #require(Support.offset(of: "import", in: textView.string))
        let color = try #require(Support.color(at: offset, in: textView))
        let light = try SyntaxThemeTests.resolve(color, isDark: false)
        let dark = try SyntaxThemeTests.resolve(color, isDark: true)
        #expect(light == SyntaxTheme.standard.rgb(for: .keyword, in: .light))
        #expect(dark == SyntaxTheme.standard.rgb(for: .keyword, in: .dark))

        // 外観を切り替えて描いても、塗り直さない
        let counter = Support.EditCounter(try #require(textView.textStorage))
        fixture.window.appearance = NSAppearance(named: .aqua)
        _ = fixture.renderText()
        fixture.window.appearance = NSAppearance(named: .darkAqua)
        _ = fixture.renderText()
        #expect(counter.attributeEdits == 0)
        #expect(controller.phase == .idle)
    }

    // MARK: - 言語の付け替えと塗り直し

    /// 言語が nil に変わったら色を外し、戻したらまた塗る（T14 の名前変更）
    @Test func changingTheLanguageRepaints() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        await controller.waitUntilIdle()
        let textView = fixture.textView
        controller.setLanguage(nil)
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: nil, "import", in: textView))
        #expect(Support.hasColor(of: nil, "\"hello\"", in: textView))
        #expect(controller.tree == nil)

        controller.setLanguage(.swift)
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: .keyword, "import", in: textView))
    }

    /// 全体の塗り直し（T13 の再読み込みの後）
    @Test func rehighlightAllRebuildsTheTree() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        await controller.waitUntilIdle()
        let storage = try #require(fixture.textView.textStorage)
        // 再読み込みのように本文を全体で置き換える
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "var reloaded = \"yes\"\n")
        controller.rehighlightAll()
        await controller.waitUntilIdle()
        #expect(Support.hasColor(of: .keyword, "var", in: fixture.textView))
        #expect(Support.hasColor(of: .string, "\"yes\"", in: fixture.textView))
        #expect(controller.tree?.text == fixture.textView.string)
    }

    /// 止めたら、編集が来ても何もしない
    @Test func stopEndsTheWork() async throws {
        let (fixture, controller) = try await Support.makeHighlightedEditor(Self.source)
        controller.stop()
        #expect(controller.isStopped)
        #expect(controller.phase == .idle)
        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        await controller.waitUntilIdle()
        #expect(controller.phase == .idle)
        #expect(fixture.textView.highlightController == nil)
    }
}

/// `TextStorageBuffer` から届いた文字の変化を `TextEdit` にして記録する
@MainActor
private final class EditRecorder: TextStorageEditObserving {
    var edits: [TextEdit] = []

    func textStorageDidEditCharacters(in editedRange: NSRange, changeInLength delta: Int) {
        edits.append(TextEdit(editedRange: editedRange.location..<NSMaxRange(editedRange), changeInLength: delta))
    }
}
