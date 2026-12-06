import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// `TextEngineAdapter`、ガター、現在行の強調、折り返し（設計書 8.1。仕様 ED-02）。
@MainActor
struct CodeEditorLayoutTests {
    private static func lines(_ count: Int, separator: String = "\n") -> String {
        (1...count).map { "let value\($0) = \($0)" }.joined(separator: separator)
    }

    // MARK: - TextKit 1 の構成

    @Test func usesTextKit1WithNonContiguousLayout() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a")
        let textView = fixture.textView
        #expect(textView.textLayoutManager == nil)
        let layoutManager = try #require(textView.layoutManager)
        #expect(layoutManager.allowsNonContiguousLayout)
        #expect(textView.textStorage === (fixture.document.buffer as? TextStorageBuffer)?.textStorage)
        #expect(!textView.isRichText)
        #expect(!textView.isAutomaticQuoteSubstitutionEnabled)
        #expect(!textView.isAutomaticDashSubstitutionEnabled)
        #expect(!textView.isAutomaticTextReplacementEnabled)
        #expect(!textView.isAutomaticSpellingCorrectionEnabled)
        #expect(!textView.isContinuousSpellCheckingEnabled)
        #expect(!textView.smartInsertDeleteEnabled)
        #expect(textView.allowsUndo)
    }

    /// 文書を差し替えると、その文書の textStorage を表示し、体裁が当たる
    @Test func attachingSwitchesTheTextStorage() async throws {
        let fixture = try await EditorTestSupport.makeEditor("first")
        let second = try await EditorTestSupport.makeDocument("second\n")
        fixture.textView.attach(second)
        #expect(fixture.text == "second\n")
        let storage = try #require(fixture.textView.textStorage)
        #expect(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == fixture.textView.textStyle.font)
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == NSColor.textColor)
        fixture.textView.attach(nil)
        #expect(fixture.text.isEmpty)
        #expect(fixture.textView.document == nil)
    }

    // MARK: - 行の矩形と行へのスクロール

    @Test func lineFragmentRectsFollowTheLines() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\r\nb\rc\nd\n")
        let engine = fixture.textView.engine
        let rects = try (0..<5).map { try #require(engine.lineFragmentRect(forLine: $0)) }
        for (upper, lower) in zip(rects, rects.dropFirst()) {
            #expect(lower.minY == upper.maxY)
            #expect(lower.height == upper.height)
        }
        // 最後の行は改行の後の空の行（extra line fragment）
        #expect(fixture.document.lineIndex.lineCount == 5)
        #expect(engine.lineFragmentRect(forLine: 5) == nil)
        #expect(engine.lineFragmentRect(forLine: -1) == nil)
    }

    @Test func emptyDocumentHasOneLine() async throws {
        let fixture = try await EditorTestSupport.makeEditor("")
        let rect = try #require(fixture.textView.engine.lineFragmentRect(forLine: 0))
        #expect(rect.height > 0)
    }

    @Test func scrollToLineShowsThatLine() async throws {
        let fixture = try await EditorTestSupport.makeEditor(Self.lines(10_000, separator: "\r\n"))
        let engine = fixture.textView.engine
        let lineIndex = fixture.document.lineIndex
        #expect(engine.visibleCharacterRange().location == 0)

        engine.scrollToLine(5_000)
        #expect(NSLocationInRange(lineIndex.lineStart(5_000), engine.visibleCharacterRange()))

        engine.scrollToLine(120)
        #expect(NSLocationInRange(lineIndex.lineStart(120), engine.visibleCharacterRange()))

        // 範囲外は最後の行と最初の行に収める
        engine.scrollToLine(1_000_000)
        #expect(NSLocationInRange(lineIndex.lineStart(9_999), engine.visibleCharacterRange()))
        engine.scrollToLine(-5)
        #expect(engine.visibleCharacterRange().location == 0)
    }

    // MARK: - ガター

    @Test(arguments: ["\n", "\r\n", "\r"])
    func gutterLinesCoverTheVisibleRange(separator: String) throws {
        let text = ["aa", "bb", "cc", "dd"].joined(separator: separator) + separator
        let lineIndex = LineIndex(text)
        let width = 2 + separator.utf16.count
        #expect(lineIndex.lineCount == 5)
        // 2 行目の途中から 3 行目の途中まで
        #expect(GutterLines.lines(in: NSRange(location: width + 1, length: width), lineIndex: lineIndex) == 1...2)
        // 文書の全体。最後の空の行も含む
        #expect(GutterLines.lines(in: NSRange(location: 0, length: lineIndex.utf16Length), lineIndex: lineIndex) == 0...4)
        // 範囲の終わりが行頭に当たるときはその行も含める
        #expect(GutterLines.lines(in: NSRange(location: 0, length: width), lineIndex: lineIndex) == 0...1)
        // 空の範囲と、文書の外にはみ出した範囲
        #expect(GutterLines.lines(in: NSRange(location: width, length: 0), lineIndex: lineIndex) == 1...1)
        #expect(GutterLines.lines(in: NSRange(location: 0, length: 1_000), lineIndex: lineIndex) == 0...4)
    }

    @Test func gutterWidthGrowsWithTheNumberOfDigits() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a")
        let gutter = fixture.editor.gutter
        let narrow = gutter.ruleThickness
        #expect(narrow > 0)
        #expect(fixture.editor.verticalRulerView === gutter)
        #expect(fixture.editor.rulersVisible)

        fixture.textView.attach(try await EditorTestSupport.makeDocument(Self.lines(12_000)))
        #expect(gutter.ruleThickness > narrow)

        // 入力で桁数が増えても追従する
        fixture.textView.attach(try await EditorTestSupport.makeDocument(Self.lines(999)))
        let threeDigits = gutter.ruleThickness
        fixture.textView.setSelectedRange(NSRange(location: 0, length: 0))
        fixture.textView.insertText("x\n", replacementRange: fixture.textView.selectedRange())
        #expect(gutter.ruleThickness > threeDigits)
    }

    /// ガターは読み上げの対象にしない（本文の読み上げに行番号が含まれる）。本文のラベルは載せる側が付ける（T11）
    @Test func gutterIsNotAnAccessibilityElement() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a")
        let gutter = fixture.editor.gutter
        #expect(!gutter.isAccessibilityElement())
        #expect(gutter.accessibilityIdentifier() == LineNumberGutter.accessibilityIdentifierValue)
        #expect(fixture.textView.accessibilityIdentifier() == CodeTextView.accessibilityIdentifierValue)
        #expect((fixture.textView.accessibilityLabel() ?? "").isEmpty)
    }

    /// ガターを要素にしなくても、本文はスクロールビューの子として VoiceOver と UI テストから届く。
    /// AppKit の既定では、要素でないルーラーがあると子が空になる（設計書 8.1）
    @Test func textViewIsAnAccessibilityChildOfTheEditor() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a")
        let children = try #require(fixture.editor.accessibilityChildren()).map { $0 as AnyObject }
        #expect(children.contains { $0 === fixture.textView })
        #expect(!children.contains { $0 === fixture.editor.gutter })
        #expect(fixture.textView.accessibilityParent() as AnyObject? === fixture.editor)
    }

    /// ガターは自分の境界の外を塗らない（本文とタブバーを覆わない。設計書 8.1）
    @Test func gutterDrawsOnlyInsideItsBounds() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\nb", size: NSSize(width: 400, height: 100))
        let gutter = fixture.editor.gutter
        #expect(gutter.clipsToBounds)
        let width = Int(gutter.bounds.width)
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width * 4, pixelsHigh: 50, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        gutter.drawHashMarksAndLabels(in: NSRect(x: 0, y: 0, width: width * 4, height: 50))
        NSGraphicsContext.restoreGraphicsState()

        #expect(try #require(rep.colorAt(x: 2, y: 25)).alphaComponent > 0)
        #expect(try #require(rep.colorAt(x: width * 3, y: 25)).alphaComponent == 0)
    }

    // MARK: - 現在行の強調

    @Test func currentLineCoversTheWholeWrappedLine() async throws {
        let long = String(repeating: "word ", count: 200)
        let fixture = try await EditorTestSupport.makeEditor("a\n\(long)\nc")
        fixture.draw()
        let engine = fixture.textView.engine
        let single = try #require(engine.lineRect(forLine: 0))
        let wrapped = try #require(engine.lineRect(forLine: 1))
        #expect(wrapped.height > single.height * 2)
        #expect(wrapped.minX == 0)
        #expect(wrapped.width == fixture.textView.bounds.width)
        #expect(fixture.textView.insertionPointLine == 0)
        fixture.textView.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(fixture.textView.insertionPointLine == 1)
    }

    /// 挿入位置の行の背景だけを塗る。選択があるときは塗らない
    @Test func currentLineBackgroundIsDrawn() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\nb\nc", size: NSSize(width: 400, height: 200))
        let textView = fixture.textView
        let visible = textView.visibleRect
        func color(atLine line: Int, in rep: NSBitmapImageRep) throws -> NSColor {
            let rect = try #require(textView.engine.lineRect(forLine: line))
            let x = Int((visible.maxX - 20 - visible.minX) * CGFloat(rep.pixelsWide) / visible.width)
            let y = Int((rect.midY - visible.minY) * CGFloat(rep.pixelsHigh) / visible.height)
            return try #require(rep.colorAt(x: x, y: y))
        }

        textView.setSelectedRange(NSRange(location: 2, length: 0))
        fixture.draw()
        var rep = try #require(fixture.renderText())
        #expect(try color(atLine: 1, in: rep) != color(atLine: 0, in: rep))
        #expect(try color(atLine: 0, in: rep) == color(atLine: 2, in: rep))

        textView.setSelectedRange(NSRange(location: 2, length: 1))
        rep = try #require(fixture.renderText())
        #expect(try color(atLine: 1, in: rep) == color(atLine: 0, in: rep))
    }

    // MARK: - 折り返し

    @Test func toggleLineWrapping() async throws {
        let long = String(repeating: "x", count: 1_000)
        let fixture = try await EditorTestSupport.makeEditor("\(long)\nnext")
        let textView = fixture.textView
        let engine = textView.engine
        let container = try #require(textView.textContainer)
        #expect(textView.isWrappingLines)
        #expect(container.widthTracksTextView)
        #expect(!fixture.editor.hasHorizontalScroller)
        let wrappedNext = try #require(engine.lineFragmentRect(forLine: 1))
        let first = try #require(engine.lineFragmentRect(forLine: 0))
        #expect(wrappedNext.minY > first.maxY)

        textView.toggleLineWrapping(nil)
        #expect(!textView.isWrappingLines)
        #expect(!container.widthTracksTextView)
        #expect(textView.isHorizontallyResizable)
        #expect(fixture.editor.hasHorizontalScroller)
        let unwrappedFirst = try #require(engine.lineFragmentRect(forLine: 0))
        let unwrappedNext = try #require(engine.lineFragmentRect(forLine: 1))
        #expect(unwrappedNext.minY == unwrappedFirst.maxY)

        textView.toggleLineWrapping(nil)
        #expect(textView.isWrappingLines)
        #expect(container.widthTracksTextView)
        #expect(try #require(engine.lineFragmentRect(forLine: 1)).minY > first.maxY)
    }

    /// 「行を折り返す」はそのエディタだけを切り替え、設定の値は変えない
    @Test func toggleDoesNotChangeTheSetting() async throws {
        let settings = EditorTestSupport.makeSettings()
        let fixture = try await EditorTestSupport.makeEditor("a", settings: settings)
        fixture.textView.toggleLineWrapping(nil)
        #expect(settings.wrapsLines)
        #expect(fixture.textView.wrapsLinesOverride == false)
    }

    @Test func wrapMenuItemShowsTheStateOfTheEditor() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a")
        let item = NSMenuItem(title: "", action: #selector(CodeTextView.toggleLineWrapping(_:)), keyEquivalent: "")
        #expect(fixture.textView.validateMenuItem(item))
        #expect(item.state == .on)
        #expect(fixture.textView.tryToPerform(#selector(CodeTextView.toggleLineWrapping(_:)), with: item))
        #expect(fixture.textView.validateMenuItem(item))
        #expect(item.state == .off)
    }

    // MARK: - 設定の反映

    @Test func settingChangesReachTheOpenEditor() async throws {
        let settings = EditorTestSupport.makeSettings()
        let fixture = try await EditorTestSupport.makeEditor("\ta", settings: settings)
        let textView = fixture.textView
        let storage = try #require(textView.textStorage)

        settings.tabWidth = 8
        settings.editorFont = EditorFont(name: "Menlo-Regular", size: 17)
        settings.wrapsLines = false
        try await waitUntil { textView.textStyle.tabWidth == 8 && !textView.isWrappingLines }

        #expect(textView.textStyle.font.fontName == "Menlo-Regular")
        #expect((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName == "Menlo-Regular")
        let paragraph = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.defaultTabInterval == textView.textStyle.spaceWidth * 8)
        #expect((textView.typingAttributes[.font] as? NSFont)?.pointSize == 17)
    }

    /// 「行を折り返す」で切り替えたエディタは、設定の折り返しが変わってもその状態を保つ
    @Test func toggledEditorKeepsItsWrappingWhenTheSettingChanges() async throws {
        let settings = EditorTestSupport.makeSettings()
        let fixture = try await EditorTestSupport.makeEditor("a", settings: settings)
        let other = try await EditorTestSupport.makeEditor("b", settings: settings)
        fixture.textView.toggleLineWrapping(nil)
        settings.wrapsLines = false
        try await waitUntil { !other.textView.isWrappingLines }
        settings.wrapsLines = true
        try await waitUntil { other.textView.isWrappingLines }
        #expect(!fixture.textView.isWrappingLines)
    }

    /// 体裁を当て直しても、ハイライトの色（文字色）は残る
    @Test func restylingKeepsForegroundColors() async throws {
        let settings = EditorTestSupport.makeSettings()
        let fixture = try await EditorTestSupport.makeEditor("let a = 1", settings: settings)
        fixture.textView.engine.applyForegroundColors([(NSRange(location: 0, length: 3), .systemPink)], in: NSRange(location: 0, length: 9))
        settings.editorFont = EditorFont(name: nil, size: 20)
        try await waitUntil { fixture.textView.textStyle.font.pointSize == 20 }
        let storage = try #require(fixture.textView.textStorage)
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemPink)
        #expect(storage.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? NSColor == .textColor)
    }

    /// 文字色の適用はアンドゥの履歴と行頭の表を変えない
    @Test func applyingColorsDoesNotTouchUndo() async throws {
        let fixture = try await EditorTestSupport.makeEditor("let a = 1")
        let delegate = UndoManagerProvidingDelegate()
        fixture.textView.delegate = delegate
        fixture.textView.engine.applyForegroundColors([(NSRange(location: 0, length: 3), .systemPink)], in: NSRange(location: 0, length: 9))
        #expect(!delegate.undoManager.canUndo)
    }

    // MARK: - 表示範囲の外をレイアウトしない

    /// 10 万行の文書で、描画、行へのスクロール、入力、現在行の移動をしても、レイアウトするのは表示範囲の付近だけ
    @Test func layoutStaysNearTheVisibleRangeInALargeDocument() async throws {
        let text = Self.lines(100_000)
        let fixture = try await EditorTestSupport.makeEditor(text, size: NSSize(width: 800, height: 600))
        let textView = fixture.textView
        let layoutManager = try #require(textView.layoutManager)
        // 実行ループの空き時間の背景レイアウトを止め、このビューの処理が求めたレイアウトだけを数える
        layoutManager.backgroundLayoutEnabled = false
        let counter = LayoutCounter()
        layoutManager.delegate = counter
        let total = text.utf16.count
        let lineIndex = fixture.document.lineIndex

        fixture.draw()
        #expect(counter.laidOutGlyphs > 0)
        #expect(counter.maximumGlyphIndex < lineIndex.lineStart(200))

        // 中ほどへ移動して描く
        counter.reset()
        textView.engine.scrollToLine(50_000)
        let visible = textView.engine.visibleCharacterRange()
        textView.setSelectedRange(NSRange(location: visible.location, length: 0))
        fixture.draw()
        // 入力と、現在行の移動
        for _ in 0..<20 {
            textView.insertText("x", replacementRange: textView.selectedRange())
            fixture.draw()
        }
        for _ in 0..<10 {
            textView.doCommand(by: #selector(NSResponder.moveDown(_:)))
            fixture.draw()
        }
        textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        fixture.draw()
        #expect(counter.laidOutGlyphs < total / 50, "laid out \(counter.laidOutGlyphs) of \(total)")
        #expect(fixture.document.lineIndex.lineCount == 100_001)
    }
}

/// 条件が満たされるまで待つ（設定の変化は `Observations` で非同期に届く）。
/// 既定の 10 秒は、CI で並行するテストがメインアクターを混ませても間に合う長さ（満たされれば、すぐに返る）
@MainActor
func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            // メインアクターが混むと、眠りから戻ったときには期限を過ぎ、条件を満たす仕事がまだ後ろに並んでいることがある。
            // 一度譲り、それまでに並んだ仕事を済ませてから最後に確かめる
            await Task.yield()
            if condition() { return }
            Issue.record("条件が時間内に満たされなかった")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}
