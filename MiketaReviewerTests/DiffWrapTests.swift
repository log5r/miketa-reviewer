import AppKit
import DiffCore
import Testing
@testable import MiketaReviewer

/// 差分ビューの折り返し（T79。設計書 8.2 の「折り返し」。仕様 DF-20、DF-05、SET-03）
@MainActor
struct DiffWrapTests {
    private static let style = EditorTextStyle(font: .monospacedSystemFont(ofSize: 12, weight: .regular), tabWidth: 4)

    /// 画面外のウィンドウに差分ビューを載せる
    @MainActor
    private final class Fixture {
        let controller: DiffViewController
        let window: NSWindow

        init(_ content: DiffViewContent, layout: DiffLayout = .sideBySide, wrapsLines: Bool = true, size: NSSize = NSSize(width: 800, height: 400)) {
            controller = DiffViewController(content: content, layout: layout, style: DiffWrapTests.style, wrapsLines: wrapsLines)
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = controller.view
            view.frame = window.contentView?.bounds ?? .zero
            view.autoresizingMask = [.width, .height]
            window.contentView?.addSubview(view)
            layoutWindow()
        }

        var table: DiffTableView { controller.tableView }
        var context: DiffRenderContext { controller.renderContext }

        func layoutWindow() {
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
        }

        func resize(width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: window.contentView?.bounds.height ?? 400))
            layoutWindow()
        }

        func height(ofRow row: Int) -> CGFloat {
            table.rect(ofRow: row).height
        }

        func row(where predicate: (DiffRow) -> Bool) throws -> Int {
            let index = controller.rows.rows.firstIndex(where: predicate)
            return try #require(index)
        }

        /// 行のセル。画面外の表はセルを配置しないので、表がするのと同じく行の大きさを与える
        func lineCell(at row: Int) throws -> DiffLineCellView {
            let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? DiffLineCellView)
            cell.frame = NSRect(origin: .zero, size: table.rect(ofRow: row).size)
            return cell
        }

        func close() {
            window.close()
        }
    }

    /// 空白で区切った語を `count` 個並べた行
    private static func words(_ count: Int, word: String = "word") -> String {
        (0..<count).map { "\(word)\($0)" }.joined(separator: " ")
    }

    /// 1 行目が短く、2 行目が長い文脈の行で、3 行目を変えた差分
    private static func longContext(_ long: String) async throws -> DiffViewContent {
        try await DiffViewContent.make(title: "a.txt", old: "short\n\(long)\nold\n", new: "short\n\(long)\nnew\n")
    }

    private static func isContext(_ row: DiffRow, new line: Int) -> Bool {
        if case .context(_, let new) = row { new == line } else { false }
    }

    // MARK: - 折り返す位置

    @Test func wrapBreaksAtWordBoundariesAndKeepsTrailingSpaces() {
        let attributes = DiffRenderContext(layout: .inline, style: Self.style, displayOptions: .init(), lineCount: 1).textAttributes
        let text = "aaaa bbbb cccc dddd"
        let width = Self.style.spaceWidth * 11
        let lines = DiffRenderContext.wrap(NSAttributedString(string: text, attributes: attributes), width: width)
        #expect(lines.count == 2)
        #expect(lines.first == 0..<10)  // "aaaa bbbb " は行末の空白を前の行に残す
        #expect(lines.last == 10..<19)
    }

    /// 1 語が欄より長ければ文字の境目で分ける。分けた行はつながって本文全体を覆う
    @Test func wrapBreaksALongWordAtCharacters() {
        let attributes = DiffRenderContext(layout: .inline, style: Self.style, displayOptions: .init(), lineCount: 1).textAttributes
        let text = String(repeating: "x", count: 100)
        let width = Self.style.spaceWidth * 30 + 1
        let lines = DiffRenderContext.wrap(NSAttributedString(string: text, attributes: attributes), width: width)
        #expect(lines.count == 4)
        #expect(lines.first?.lowerBound == 0)
        #expect(lines.last?.upperBound == 100)
        for (previous, next) in zip(lines, lines.dropFirst()) {
            #expect(previous.upperBound == next.lowerBound)
        }
        #expect(lines.dropLast().allSatisfy { $0.count == 30 })
    }

    @Test func lineIndexOfOffsetPutsBoundariesOnTheNextLine() {
        let lines = [0..<10, 10..<20, 20..<25]
        #expect(DiffRenderContext.lineIndex(ofOffset: 0, in: lines) == 0)
        #expect(DiffRenderContext.lineIndex(ofOffset: 9, in: lines) == 0)
        #expect(DiffRenderContext.lineIndex(ofOffset: 10, in: lines) == 1)
        #expect(DiffRenderContext.lineIndex(ofOffset: 25, in: lines) == 2)
    }

    // MARK: - 行の高さ

    @Test(arguments: [DiffLayout.sideBySide, .inline])
    func longLinesGrowTheirRowsAndShortLinesKeepTheBaseHeight(layout: DiffLayout) async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(80)), layout: layout)
        defer { fixture.close() }
        let base = fixture.context.rowHeight
        let short = try fixture.row { Self.isContext($0, new: 0) }
        let long = try fixture.row { Self.isContext($0, new: 1) }

        #expect(fixture.height(ofRow: short) == base)
        let count = fixture.controller.visualLineCount(ofRow: long)
        #expect(count >= 2)
        #expect(fixture.height(ofRow: long) == base + CGFloat(count - 1) * fixture.context.lineHeight)
        // 見出しの行は基本の高さのまま
        #expect(fixture.height(ofRow: 0) == base)
    }

    /// 並列表示の変更の行は、左右の折り返した行の多い方に合わせる（DF-05 の整列）。詰め行の側は数えない
    @Test func sideBySideRowsUseTheTallerSide() async throws {
        let content = try await DiffViewContent.make(
            title: "a.txt", old: "keep\n\(Self.words(30, word: "old"))\n", new: "keep\n\(Self.words(120, word: "new"))\nadded\n"
        )
        let fixture = Fixture(content)
        defer { fixture.close() }
        let pair = try fixture.row { if case .pair(.some, .some) = $0 { true } else { false } }
        let cell = try fixture.lineCell(at: pair)
        let left = fixture.context.visualLines(for: try #require(cell.left)).count
        let right = fixture.context.visualLines(for: try #require(cell.right)).count
        #expect(right > left)
        #expect(fixture.height(ofRow: pair) == fixture.context.rowHeight(lineCount: right))

        let fillerRow = try fixture.row { if case .pair(nil, .some) = $0 { true } else { false } }
        #expect(fixture.height(ofRow: fillerRow) == fixture.context.rowHeight)
    }

    @Test func narrowingTheWindowRewrapsTheLines() async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(40)))
        defer { fixture.close() }
        let long = try fixture.row { Self.isContext($0, new: 1) }
        let wide = fixture.height(ofRow: long)

        fixture.resize(width: 500)
        let narrow = fixture.height(ofRow: long)
        #expect(narrow > wide)

        fixture.resize(width: 1600)
        #expect(fixture.height(ofRow: long) < narrow)
    }

    /// 折り返す幅は、行のセルの本文の欄の幅に合う（欄の外に文字がはみ出さない）
    @Test func wrapWidthMatchesTheCellTextArea() async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(80)))
        defer { fixture.close() }
        let long = try fixture.row { Self.isContext($0, new: 1) }
        let cell = try fixture.lineCell(at: long)
        let area = fixture.context.textArea(.right, in: cell.bounds)
        let wrapWidth = try #require(fixture.context.wrapWidth)
        #expect(abs(area.width - 4 - wrapWidth) < 0.5)
        let side = try #require(cell.right)
        for line in fixture.context.visualLines(for: side) {
            let text = DiffRenderContext.substring(of: side.text, line).trimmingCharacters(in: .whitespaces)
            let width = NSAttributedString(string: text, attributes: fixture.context.textAttributes).size().width
            #expect(width <= wrapWidth + 0.5)
        }
    }

    // MARK: - 切り替え

    @Test func togglingSwitchesOnlyThisViewAndHidesTheHorizontalScroller() async throws {
        let fixture = Fixture(try await Self.longContext(String(repeating: "x", count: 400)), wrapsLines: false)
        defer { fixture.close() }
        let long = try fixture.row { Self.isContext($0, new: 1) }
        #expect(fixture.height(ofRow: long) == fixture.context.rowHeight)
        fixture.controller.setHorizontalOffset(100)
        #expect(!fixture.controller.horizontalScroller.isHidden)

        fixture.controller.toggleLineWrapping(nil)
        #expect(fixture.controller.wrapsLines)
        #expect(fixture.controller.wrapsLinesOverride == true)
        #expect(fixture.height(ofRow: long) > fixture.context.rowHeight)
        #expect(fixture.context.horizontalOffset == 0)
        #expect(fixture.controller.maximumHorizontalOffset == 0)
        #expect(fixture.controller.horizontalScroller.isHidden)
        fixture.controller.scrollHorizontally(by: 50)
        #expect(fixture.context.horizontalOffset == 0)

        fixture.controller.toggleLineWrapping(nil)
        #expect(!fixture.controller.wrapsLines)
        #expect(fixture.height(ofRow: long) == fixture.context.rowHeight)
        #expect(!fixture.controller.horizontalScroller.isHidden)
    }

    /// 設定の折り返しは、表示メニューで切り替えていないビューにだけ当たる
    @Test func settingsApplyUntilTheMenuToggles() async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(80)), wrapsLines: false)
        defer { fixture.close() }
        fixture.controller.settingsWrapsLines = true
        #expect(fixture.controller.wrapsLines)
        fixture.controller.settingsWrapsLines = false
        #expect(!fixture.controller.wrapsLines)

        fixture.controller.toggleLineWrapping(nil)
        #expect(fixture.controller.wrapsLines)
        fixture.controller.settingsWrapsLines = true
        fixture.controller.settingsWrapsLines = false
        #expect(fixture.controller.wrapsLines)
    }

    @Test func menuItemShowsTheStateAndSharesTheEditorAction() async throws {
        #expect(#selector(DiffViewController.toggleLineWrapping(_:)) == #selector(CodeTextView.toggleLineWrapping(_:)))
        let fixture = Fixture(try await Self.longContext("x"), wrapsLines: false)
        defer { fixture.close() }
        let item = NSMenuItem(title: "", action: #selector(DiffViewController.toggleLineWrapping(_:)), keyEquivalent: "")
        #expect(fixture.controller.validateMenuItem(item))
        #expect(item.state == .off)
        fixture.controller.toggleLineWrapping(item)
        #expect(fixture.controller.validateMenuItem(item))
        #expect(item.state == .on)
    }

    /// 切り替えても、見ていた行の近くを見せたままにする
    @Test func togglingKeepsTheVisibleLine() async throws {
        let lines = (0..<200).map { $0 % 3 == 0 ? Self.words(60, word: "w\($0)_") : "line \($0)" }
        var new = lines
        new[150] = "changed"
        let content = try await DiffViewContent.make(
            title: "a.txt", old: lines.map { $0 + "\n" }.joined(), new: new.map { $0 + "\n" }.joined()
        )
        let fixture = Fixture(content, wrapsLines: false)
        defer { fixture.close() }
        fixture.controller.expand(try #require(fixture.controller.rows.rows.compactMap {
            if case .collapsed(let gap) = $0 { gap } else { nil }
        }.first), .all)
        let target = try fixture.row { Self.isContext($0, new: 120) }
        fixture.controller.scrollView.contentView.scroll(to: NSPoint(x: 0, y: fixture.table.rect(ofRow: target).minY))
        fixture.controller.scrollView.reflectScrolledClipView(fixture.controller.scrollView.contentView)
        let before = try #require(fixture.controller.visibleAnchor())

        fixture.controller.toggleLineWrapping(nil)
        let after = try #require(fixture.controller.visibleAnchor())
        #expect(after.new == before.new)
    }

    // MARK: - 選択と検索

    /// 折り返した 2 行目の点は 2 行目の文字の位置になり、その位置の矩形は 2 行目に来る
    @Test func pointsAndRectsFollowTheWrappedLines() async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(80)), layout: .inline)
        defer { fixture.close() }
        let row = try fixture.row { Self.isContext($0, new: 1) }
        let cell = try fixture.lineCell(at: row)
        let side = try #require(cell.left)
        let lines = fixture.context.visualLines(for: side)
        try #require(lines.count >= 2)

        let frame = fixture.table.rect(ofRow: row)
        let top = fixture.context.textTop(of: side.text, lineCount: lines.count)
        let origin = fixture.context.textOrigin(.left, in: NSRect(origin: .zero, size: frame.size))
        let point = NSPoint(x: frame.minX + origin + 1, y: frame.minY + top + fixture.context.lineHeight * 1.5)
        let position = fixture.controller.textPosition(at: point, column: .left)
        #expect(position.row == row)
        #expect(position.offset == lines[1].lowerBound)

        let rects = cell.rects(forCharacters: lines[1].lowerBound..<(lines[1].lowerBound + 3), in: .left)
        #expect(rects.count == 1)
        let rect = try #require(rects.first)
        #expect(rect.minY >= top + fixture.context.lineHeight - 0.5)
        #expect(abs(rect.minX - (origin)) < 1)

        // 2 行にまたがる範囲は、折り返した行ごとの矩形になる
        let spanning = cell.rects(forCharacters: (lines[0].upperBound - 2)..<(lines[1].lowerBound + 2), in: .left)
        #expect(spanning.count == 2)
    }

    /// 折り返している間に検索の一致へスクロールしても、横にずらさない
    @Test func scrollingTextToVisibleDoesNotShiftHorizontally() async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(80)))
        defer { fixture.close() }
        let row = try fixture.row { Self.isContext($0, new: 1) }
        let length = fixture.controller.lineText(row: row, column: .right).utf16.count
        let selection = DiffTextSelection(
            column: .right, anchor: DiffTextPosition(row: row, offset: length - 3), head: DiffTextPosition(row: row, offset: length)
        )
        fixture.controller.scrollTextToVisible(selection)
        #expect(fixture.context.horizontalOffset == 0)
    }

    /// 行が見える範囲より高くても、選択（検索の一致）のある折り返した行まで縦にスクロールする
    @Test func scrollingTextToVisibleRevealsTheWrappedLineInATallRow() async throws {
        let fixture = Fixture(try await Self.longContext(Self.words(600)), size: NSSize(width: 600, height: 200))
        defer { fixture.close() }
        let row = try fixture.row { Self.isContext($0, new: 1) }
        let visible = { fixture.controller.scrollView.contentView.bounds }
        try #require(fixture.height(ofRow: row) > visible().height * 2)

        let text = fixture.controller.lineText(row: row, column: .right)
        let length = text.utf16.count
        let end = DiffTextSelection(
            column: .right, anchor: DiffTextPosition(row: row, offset: length - 5), head: DiffTextPosition(row: row, offset: length)
        )
        fixture.controller.scrollTextToVisible(end)
        let endRect = fixture.controller.wrappedTextRect(of: end)
        #expect(endRect.height < fixture.height(ofRow: row))
        #expect(visible().minY <= endRect.minY && endRect.maxY <= visible().maxY)

        // 同じ行の先頭の一致へ戻る
        let start = DiffTextSelection(
            column: .right, anchor: DiffTextPosition(row: row, offset: 0), head: DiffTextPosition(row: row, offset: 4)
        )
        fixture.controller.scrollTextToVisible(start)
        let startRect = fixture.controller.wrappedTextRect(of: start)
        #expect(visible().minY <= startRect.minY && startRect.maxY <= visible().maxY)
    }
}
