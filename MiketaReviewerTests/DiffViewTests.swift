import AppKit
import DiffCore
import Testing
@testable import MiketaReviewer

/// 差分ビューの土台（T42。設計書 8.2。仕様 DF-01、DF-04、DF-05、DF-07、NFR-09）
@MainActor
struct DiffViewTests {
    private static let style = EditorTextStyle(font: .monospacedSystemFont(ofSize: 12, weight: .regular), tabWidth: 4)

    /// 画面外のウィンドウに差分ビューを載せる
    @MainActor
    private final class Fixture {
        let controller: DiffViewController
        let window: NSWindow

        init(_ content: DiffViewContent, layout: DiffLayout = .sideBySide, context: Int = 3, size: NSSize = NSSize(width: 800, height: 300)) {
            controller = DiffViewController(content: content, layout: layout, context: context, style: DiffViewTests.style)
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = controller.view
            view.frame = window.contentView?.bounds ?? .zero
            view.autoresizingMask = [.width, .height]
            window.contentView?.addSubview(view)
            layoutWindow()
        }

        var table: DiffTableView { controller.tableView }

        func layoutWindow() {
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
        }

        func cell(at row: Int) -> NSView? {
            table.view(atColumn: 0, row: row, makeIfNecessary: true)
        }

        func close() {
            window.close()
        }
    }

    private static func numbered(_ count: Int, prefix: String = "line") -> [String] {
        (0..<count).map { "\(prefix) \($0)" }
    }

    private static func text(_ lines: [String]) -> String {
        lines.map { $0 + "\n" }.joined()
    }

    /// 40 行の中の 1 行（20 行目）を変えた差分。前後に折りたたみの行ができる
    private static func singleChange() async throws -> DiffViewContent {
        let old = numbered(40)
        var new = old
        new[20] = "changed 20"
        return try await DiffViewContent.make(title: "a.txt", old: text(old), new: text(new))
    }

    /// 300 行の中で 3 行を変え、100 行目の前に 2 行を足した差分
    private static func longChange() async throws -> DiffViewContent {
        let old = numbered(300)
        var new = old
        for line in [50, 120, 200] {
            new[line] = "changed \(line)"
        }
        new.insert(contentsOf: ["inserted 1", "inserted 2"], at: 100)
        return try await DiffViewContent.make(title: "long.txt", old: text(old), new: text(new))
    }

    // MARK: - 内容

    @Test func contentSplitsLinesWithoutLineBreaks() async throws {
        let content = try await DiffViewContent.make(title: "a.txt", old: "a\r\nb\rc\n", new: "a\nb")
        #expect(content.oldLines == ["a", "b", "c"])
        #expect(content.newLines == ["a", "b"])
        #expect(content.diff.old.lineCount == 3)
        #expect(content.diff.new.lineCount == 2)
    }

    @Test func columnCountExpandsTabs() {
        #expect(DiffViewContent.columnCount(of: "abc", tabWidth: 4) == 3)
        #expect(DiffViewContent.columnCount(of: "\tab", tabWidth: 4) == 6)
        #expect(DiffViewContent.columnCount(of: "ab\tc", tabWidth: 4) == 5)
        #expect(DiffViewContent.columnCount(of: "ab\tc", tabWidth: 0) == 4)
    }

    // MARK: - 行の数（DF-01、DF-05）

    /// 表の行は行モデルの行と 1 対 1。並列とインラインのどちらでも
    @Test(arguments: [DiffLayout.sideBySide, .inline])
    func rowCountMatchesTheRowModel(layout: DiffLayout) async throws {
        let content = try await Self.longChange()
        let fixture = Fixture(content, layout: layout)
        defer { fixture.close() }

        let expected = DiffRowBuilder.rows(for: content.diff, layout: layout, context: 3)
        #expect(fixture.controller.rows == expected)
        #expect(fixture.table.numberOfRows == expected.rows.count)
    }

    /// 並列の変更の行は、片側がなければ詰め行になる。インラインの文脈は 1 つの欄に旧と新の行番号を持つ
    @Test func sidesOfRows() async throws {
        let content = try await DiffViewContent.make(title: "a.txt", old: "a\nb\n", new: "a\nB\nc\n")
        let controller = DiffViewController(content: content, style: Self.style)

        let (left, right) = controller.sides(of: .pair(old: nil, new: 2))
        #expect(left?.kind == .filler)
        #expect(right == DiffLineSide(kind: .added, oldNumber: nil, newNumber: 2, text: "c", reference: DiffLineReference(side: .new, line: 2)))

        let (old, new) = controller.sides(of: .pair(old: 1, new: 1))
        #expect(old == DiffLineSide(kind: .removed, oldNumber: 1, newNumber: nil, text: "b", reference: DiffLineReference(side: .old, line: 1)))
        #expect(new == DiffLineSide(kind: .added, oldNumber: nil, newNumber: 1, text: "B", reference: DiffLineReference(side: .new, line: 1)))

        controller.layout = .inline
        let (inline, none) = controller.sides(of: .context(old: 0, new: 0))
        #expect(inline == DiffLineSide(kind: .context, oldNumber: 0, newNumber: 0, text: "a", reference: DiffLineReference(side: .new, line: 0)))
        #expect(none == nil)
    }

    // MARK: - 展開（DF-04）

    /// 折りたたみのボタンで行を挿入する。表を作り直さないので、ほかの行のセルはそのまま残る
    @Test func expandingInsertsRowsWithoutReloadingTheTable() async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content, size: NSSize(width: 800, height: 600))
        defer { fixture.close() }
        let header = try #require(fixture.cell(at: 0))
        let before = fixture.table.numberOfRows

        let index = try #require(fixture.controller.rows.rows.firstIndex {
            if case .collapsed(let gap) = $0 { gap.region == 1 } else { false }
        })
        let cell = try #require(fixture.cell(at: index) as? DiffCollapsedCellView)
        try #require(cell.buttons[.all]).performClick(nil)
        fixture.layoutWindow()

        let expected = DiffRowBuilder.rows(for: content.diff, layout: .sideBySide, context: 3, expansions: {
            var expansions = DiffExpansions()
            expansions.expand(DiffGap(region: 1, old: 24..<40, new: 24..<40), .all)
            return expansions
        }())
        #expect(fixture.controller.rows == expected)
        #expect(fixture.table.numberOfRows == expected.rows.count)
        #expect(fixture.table.numberOfRows > before)
        #expect(!fixture.controller.rows.rows.contains { if case .collapsed(let gap) = $0 { gap.region == 1 } else { false } })
        #expect(fixture.table.view(atColumn: 0, row: 0, makeIfNecessary: false) === header)
    }

    /// 一部を展開すると、折りたたみの行は残り、隠れた行の数が減る
    @Test func expandingPartlyUpdatesTheCollapsedRow() async throws {
        let content = try await Self.longChange()
        let fixture = Fixture(content, size: NSSize(width: 800, height: 600))
        defer { fixture.close() }
        let gap = try #require(fixture.controller.rows.rows.lazy.compactMap { row -> DiffGap? in
            if case .collapsed(let gap) = row, gap.region == 1 { gap } else { nil }
        }.first)

        fixture.controller.expand(gap, .up)

        #expect(fixture.table.numberOfRows == fixture.controller.rows.rows.count)
        let index = try #require(fixture.controller.rows.rows.firstIndex { if case .collapsed(let gap) = $0 { gap.region == 1 } else { false } })
        let cell = try #require(fixture.cell(at: index) as? DiffCollapsedCellView)
        #expect(cell.label.stringValue == DiffPresentation.collapsedLabel(count: gap.old.count - DiffExpansions.defaultStep))
    }

    /// 先頭の折りたたみには「下へ」が、末尾の折りたたみには「上へ」がない（その側にハンクがない）
    @Test func collapsedRowsShowOnlyMeaningfulDirections() async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content, size: NSSize(width: 800, height: 900))
        defer { fixture.close() }
        let collapsed = fixture.controller.rows.rows.indices.filter {
            if case .collapsed = fixture.controller.rows.rows[$0] { true } else { false }
        }
        #expect(collapsed.count == 2)
        let first = try #require(fixture.cell(at: collapsed[0]) as? DiffCollapsedCellView)
        let last = try #require(fixture.cell(at: collapsed[1]) as? DiffCollapsedCellView)

        #expect(first.buttons[.up]?.isHidden == false)
        #expect(first.buttons[.down]?.isHidden == true)
        #expect(last.buttons[.up]?.isHidden == true)
        #expect(last.buttons[.down]?.isHidden == false)
        #expect(first.buttons[.all]?.isHidden == false)
    }

    // MARK: - レイアウトの切り替え（DF-01）

    /// 切り替えても、見ていた行が同じ位置に見えたまま
    @Test(arguments: [DiffLayout.sideBySide, .inline])
    func switchingLayoutKeepsTheVisibleLine(from layout: DiffLayout) async throws {
        let content = try await Self.longChange()
        let fixture = Fixture(content, layout: layout, context: 1000)
        defer { fixture.close() }
        let target = try #require(fixture.controller.rows.rows.firstIndex(of: .context(old: 150, new: 152)))
        fixture.table.scroll(NSPoint(x: 0, y: fixture.table.rect(ofRow: target).minY + 5))
        let anchor = try #require(fixture.controller.visibleAnchor())
        #expect(anchor.new == 152)

        fixture.controller.toggleDiffLayout(nil)
        fixture.layoutWindow()

        #expect(fixture.controller.layout != layout)
        #expect(fixture.table.numberOfRows == fixture.controller.rows.rows.count)
        let after = try #require(fixture.controller.visibleAnchor())
        #expect(after.new == anchor.new)
        #expect(after.old == anchor.old)
        #expect(abs(after.offset - anchor.offset) < 1)
    }

    /// 大きな置き換えの途中を見ていてインラインに切り替えると、旧側の削除の行ではなく新側の追加の行に戻る
    @Test func switchingToInlinePrefersTheNewSideOfAReplacement() async throws {
        let old = Self.numbered(200, prefix: "old")
        let new = Self.numbered(200, prefix: "new")
        let content = try await DiffViewContent.make(title: "a.txt", old: Self.text(old), new: Self.text(new))
        let fixture = Fixture(content)
        defer { fixture.close() }
        let target = try #require(fixture.controller.rows.rows.firstIndex(of: .pair(old: 120, new: 120)))
        fixture.table.scroll(NSPoint(x: 0, y: fixture.table.rect(ofRow: target).minY))
        let anchor = try #require(fixture.controller.visibleAnchor())
        #expect(anchor.new == 120)

        fixture.controller.layout = .inline
        fixture.layoutWindow()

        let after = try #require(fixture.controller.visibleAnchor())
        #expect(after.new == 120)
        #expect(after.old == nil)
        // 新側の番号がなければ、旧側の番号で探す
        #expect(DiffViewController.anchorRow(.init(old: 5, new: nil, offset: 0), in: fixture.controller.rows.rows)
            == fixture.controller.rows.rows.firstIndex(of: .removed(old: 5)))
    }

    // MARK: - 文脈行数（T52。SET-04）

    /// 文脈行数を変えると組み立て直し、見ていた行を同じ位置に見せたまま、折りたたみの行の数が変わる
    @Test func changingContextLinesRebuildsAndKeepsTheVisibleLine() async throws {
        let content = try await Self.longChange()
        let fixture = Fixture(content, context: 3)
        defer { fixture.close() }
        let target = try #require(fixture.controller.rows.rows.firstIndex(of: .context(old: 121, new: 123)))
        fixture.table.scroll(NSPoint(x: 0, y: fixture.table.rect(ofRow: target).minY))
        let anchor = try #require(fixture.controller.visibleAnchor())
        let rowCount = fixture.controller.rows.rows.count

        fixture.controller.contextLineCount = 10
        fixture.layoutWindow()

        #expect(fixture.controller.rows.rows.count > rowCount)
        #expect(fixture.table.numberOfRows == fixture.controller.rows.rows.count)
        let after = try #require(fixture.controller.visibleAnchor())
        #expect(after.new == anchor.new)
        #expect(abs(after.offset - anchor.offset) < 1)

        // 0 行では変更の行だけが残る
        fixture.controller.contextLineCount = 0
        #expect(!fixture.controller.rows.rows.contains { if case .context = $0 { true } else { false } })
    }

    /// 文脈行数を変えると、展開の状態は捨てる（折りたたみの区間が変わるため）
    @Test func changingContextLinesDropsExpansions() async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content)
        defer { fixture.close() }
        fixture.controller.expand(DiffGap(region: 0, old: 0..<17, new: 0..<17), .all)
        #expect(!fixture.controller.rows.rows.contains { if case .collapsed(let gap) = $0 { gap.region == 0 } else { false } })

        fixture.controller.contextLineCount = 2

        #expect(fixture.controller.rows.rows.contains { if case .collapsed(let gap) = $0 { gap.region == 0 } else { false } })
    }

    /// 展開した状態は切り替えても残る
    @Test func switchingLayoutKeepsExpansions() async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content)
        defer { fixture.close() }
        fixture.controller.expand(DiffGap(region: 0, old: 0..<17, new: 0..<17), .all)

        fixture.controller.layout = .inline

        #expect(!fixture.controller.rows.rows.contains { if case .collapsed(let gap) = $0 { gap.region == 0 } else { false } })
    }

    /// 表示メニューの項目の題名は、次に切り替える先
    @Test func menuItemTitleFollowsTheLayout() async throws {
        let content = try await Self.singleChange()
        let controller = DiffViewController(content: content, style: Self.style)
        let item = NSMenuItem(title: "", action: #selector(DiffViewController.toggleDiffLayout(_:)), keyEquivalent: "")

        #expect(controller.validateMenuItem(item))
        #expect(item.title == String(localized: "Show Diff Inline"))
        controller.toggleDiffLayout(nil)
        #expect(controller.layout == .inline)
        #expect(controller.validateMenuItem(item))
        #expect(item.title == String(localized: "Show Diff Side by Side"))
    }

    @Test func viewMenuAndToolbarSendTheSameAction() throws {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let viewMenu = try #require(mainMenu.menu.items[3].submenu)
        let item = try #require(viewMenu.items.first { $0.action == #selector(DiffViewController.toggleDiffLayout(_:)) })
        #expect(item.target == nil)
        #expect(item.keyEquivalent.isEmpty)

        let toolbarItem = WorkspaceToolbar.makeDiffLayoutItem()
        #expect(toolbarItem.action == item.action)
        #expect(toolbarItem.target == nil)
        #expect(toolbarItem.isHidden)
        #expect(toolbarItem.image != nil)
        #expect(toolbarItem.label == DiffPresentation.layoutToolbarLabel)
    }

    // MARK: - 横スクロール（K13）

    @Test func horizontalOffsetIsClampedToTheWidestLine() async throws {
        let long = String(repeating: "x", count: 500)
        let content = try await DiffViewContent.make(title: "a.txt", old: "a\n\(long)\n", new: "b\n\(long)\n")
        let fixture = Fixture(content)
        defer { fixture.close() }
        let maximum = fixture.controller.maximumHorizontalOffset
        #expect(maximum > 0)
        #expect(!fixture.controller.horizontalScroller.isHidden)

        fixture.controller.scrollHorizontally(by: 100)
        #expect(fixture.controller.renderContext.horizontalOffset == 100)
        #expect(abs(fixture.controller.horizontalScroller.doubleValue - Double(100 / maximum)) < 0.001)

        fixture.controller.setHorizontalOffset(.greatestFiniteMagnitude)
        #expect(fixture.controller.renderContext.horizontalOffset == maximum)
        fixture.controller.scrollHorizontally(by: -.greatestFiniteMagnitude)
        #expect(fixture.controller.renderContext.horizontalOffset == 0)
    }

    /// 全角の文字を含む行は、空白の幅で数えず、描くときの幅で測る（同じ文字数の ASCII の行より広い）
    @Test func fullWidthLinesAreMeasuredByRenderedWidth() async throws {
        let ascii = try await DiffViewContent.make(title: "a.txt", old: "a\n", new: String(repeating: "x", count: 200) + "\n")
        let japanese = try await DiffViewContent.make(title: "a.txt", old: "a\n", new: String(repeating: "あ", count: 200) + "\n")
        let asciiWidth = DiffViewController.widestTextWidth(of: ascii, style: Self.style)
        let japaneseWidth = DiffViewController.widestTextWidth(of: japanese, style: Self.style)
        #expect(asciiWidth == 200 * Self.style.spaceWidth)
        let measured = NSAttributedString(string: String(repeating: "あ", count: 200), attributes: [.font: Self.style.font]).size().width
        #expect(japaneseWidth >= measured)
        #expect(japaneseWidth > asciiWidth)

        let fixture = Fixture(japanese)
        defer { fixture.close() }
        fixture.controller.setHorizontalOffset(.greatestFiniteMagnitude)
        let textWidth = fixture.controller.renderContext.textWidth(inRowWidth: fixture.table.bounds.width)
        // 最後までずらすと、行の終わりが見える範囲に入る
        #expect(fixture.controller.renderContext.horizontalOffset + textWidth >= measured)
    }

    @Test func shortLinesHideTheHorizontalScroller() async throws {
        let content = try await DiffViewContent.make(title: "a.txt", old: "a\n", new: "b\n")
        let fixture = Fixture(content)
        defer { fixture.close() }
        #expect(fixture.controller.maximumHorizontalOffset == 0)
        #expect(fixture.controller.horizontalScroller.isHidden)
    }

    // MARK: - 読み上げ（NFR-09）

    @Test func accessibilityLabelsOfLines() async throws {
        let content = try await DiffViewContent.make(title: "dir/a.txt", old: "a\nb\nc\n", new: "a\nB\nc\ne")
        let controller = DiffViewController(content: content, style: Self.style)
        let one = "1", two = "2", four = "4"
        let a = "a", b = "b", capitalB = "B", e = "e"

        #expect(controller.accessibilityLabel(for: .fileHeader) == "dir/a.txt")
        #expect(controller.accessibilityLabel(for: .context(old: 0, new: 0)) == String(localized: "Unchanged, line \(one): \(a)"))
        #expect(controller.accessibilityLabel(for: .removed(old: 1)) == String(localized: "Removed, line \(two): \(b)"))
        #expect(controller.accessibilityLabel(for: .added(new: 1)) == String(localized: "Added, line \(two): \(capitalB)"))
        let removed = String(localized: "Removed, line \(two): \(b)")
        let added = String(localized: "Added, line \(two): \(capitalB)")
        #expect(controller.accessibilityLabel(for: .pair(old: 1, new: 1)) == String(localized: "\(removed). \(added)"))
        // 詰め行の側は読まない
        #expect(controller.accessibilityLabel(for: .pair(old: nil, new: 3)).hasPrefix(String(localized: "Added, line \(four): \(e)")))
        // 末尾に改行のない行
        #expect(
            controller.accessibilityLabel(for: .added(new: 3))
                == String(localized: "Added, line \(four): \(e)") + String(localized: ", No Newline at End")
        )
        let hunk = try #require(controller.rows.hunks.first)
        #expect(controller.accessibilityLabel(for: .hunkHeader(hunk)) == String(localized: "Hunk, \(hunk.header)"))
    }

    /// 旧と新で行番号が違う文脈の行は、両方の番号を読む
    @Test func accessibilityLabelOfShiftedContext() async throws {
        let content = try await DiffViewContent.make(title: "a.txt", old: "x\n", new: "w\nx\n")
        let controller = DiffViewController(content: content, style: Self.style)
        let one = "1", two = "2", x = "x"
        #expect(
            controller.accessibilityLabel(for: .context(old: 0, new: 1))
                == String(localized: "Unchanged, old line \(one), new line \(two): \(x)")
        )
    }

    /// 表のどの行のセルにも、行のラベルが付く
    @Test(arguments: [DiffLayout.sideBySide, .inline])
    func everyCellCarriesItsRowLabel(layout: DiffLayout) async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content, layout: layout, size: NSSize(width: 800, height: 900))
        defer { fixture.close() }

        #expect(fixture.table.accessibilityIdentifier() == DiffViewController.tableAccessibilityIdentifier)
        for (index, row) in fixture.controller.rows.rows.enumerated() {
            let cell = try #require(fixture.cell(at: index))
            #expect(cell.isAccessibilityElement())
            #expect(cell.accessibilityLabel() == fixture.controller.accessibilityLabel(for: row), "row \(index)")
        }
    }

    /// 見出しと折りたたみの行は選べない
    @Test func onlyLineRowsAreSelectable() async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content)
        defer { fixture.close() }
        for (index, row) in fixture.controller.rows.rows.enumerated() {
            let lines = DiffViewController.lines(of: row)
            #expect(fixture.controller.tableView(fixture.table, shouldSelectRow: index) == (lines.old != nil || lines.new != nil))
        }
    }

    // MARK: - 色と記号（DF-07）

    @Test func markersShowChangesWithoutColor() {
        #expect(DiffPresentation.marker(for: .added) == "+")
        #expect(DiffPresentation.marker(for: .removed) == "−")
        #expect(DiffPresentation.marker(for: .context).isEmpty)
        #expect(DiffPresentation.marker(for: .filler).isEmpty)
    }

    /// 追加・削除の背景はセマンティックカラーで、ライトとダークで色が変わる。「コントラストを上げる」で濃くなる
    @Test(arguments: [DiffPresentation.LineKind.added, .removed])
    func backgroundFollowsAppearanceAndContrast(kind: DiffPresentation.LineKind) throws {
        let normal = try #require(DiffPresentation.background(for: kind, increasedContrast: false))
        let increased = try #require(DiffPresentation.background(for: kind, increasedContrast: true))

        #expect(try Self.resolve(normal, isDark: false).rgb != Self.resolve(normal, isDark: true).rgb)
        #expect(try abs(Self.resolve(normal, isDark: false).alpha - 0.12) < 0.01)
        #expect(try abs(Self.resolve(increased, isDark: false).alpha - 0.24) < 0.01)
        #expect(try abs(Self.resolve(increased, isDark: true).alpha - 0.24) < 0.01)
    }

    @Test func contextAndFillerHaveNoBackground() {
        for increasedContrast in [false, true] {
            #expect(DiffPresentation.background(for: .context, increasedContrast: increasedContrast) == nil)
            #expect(DiffPresentation.background(for: .filler, increasedContrast: increasedContrast) == nil)
        }
    }

    /// 「カラーで区別しない」では記号を太くする
    @Test func differentiateWithoutColorEmboldensMarkers() {
        let context = DiffRenderContext(layout: .sideBySide, style: Self.style, displayOptions: .init(), lineCount: 10)
        let regular = context.markerAttributes(for: .added)[.font] as? NSFont
        context.displayOptions = .init(increasedContrast: false, differentiateWithoutColor: true)
        let bold = context.markerAttributes(for: .added)[.font] as? NSFont
        #expect(regular != nil)
        #expect(bold != nil)
        #expect(regular != bold)
    }

    /// 表示の設定の変化を受けて、描く値を変える
    @Test func displayOptionsChangeUpdatesTheRenderContext() async throws {
        let content = try await Self.singleChange()
        let fixture = Fixture(content)
        defer { fixture.close() }
        let options = DiffPresentation.DisplayOptions(increasedContrast: true, differentiateWithoutColor: true)

        fixture.controller.displayOptionsDidChange(options)

        #expect(fixture.controller.renderContext.displayOptions == options)
    }

    // MARK: - 補助

    /// 外観の中で色を sRGB にする
    private static func resolve(_ color: NSColor, isDark: Bool) throws -> (rgb: UInt32, alpha: CGFloat) {
        let appearance = try #require(NSAppearance(named: isDark ? .darkAqua : .aqua))
        var result: (UInt32, CGFloat)?
        appearance.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB).map { (ColorContrast.rgb($0), $0.alphaComponent) }
        }
        return try #require(result)
    }
}
