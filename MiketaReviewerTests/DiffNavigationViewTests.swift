import AppKit
import DiffCore
import Testing
@testable import MiketaReviewer

/// 差分ビューの移動、選択、コピー、検索、スクローラの横の印（T45。設計書 8.2 の「移動、選択、コピー、検索」。仕様 DF-06）。
///
/// 検索バーを出すと検索ペーストボード（ユーザーのすべてのアプリで共有）に書き込まれるので、検索バーを出さず、検索もしない
/// （設計書 10.2。T19 のテストと同じ）。クライアントの文字列と選択の行き来、標準の検証だけを確かめる
@MainActor
struct DiffNavigationViewTests {
    private static let style = EditorTextStyle(font: .monospacedSystemFont(ofSize: 12, weight: .regular), tabWidth: 4)

    /// 画面外のウィンドウに差分ビューを載せる
    @MainActor
    private final class Fixture {
        let controller: DiffViewController
        let window: NSWindow

        init(_ content: DiffViewContent, layout: DiffLayout = .sideBySide, size: NSSize = NSSize(width: 800, height: 300)) {
            controller = DiffViewController(content: content, layout: layout, context: 3, style: DiffNavigationViewTests.style)
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let view = controller.view
            view.frame = window.contentView?.bounds ?? .zero
            view.autoresizingMask = [.width, .height]
            window.contentView?.addSubview(view)
            window.layoutIfNeeded()
            window.contentView?.layoutSubtreeIfNeeded()
        }

        var table: DiffTableView { controller.tableView }
        var rows: DiffRows { controller.rows }

        func close() {
            window.close()
        }
    }

    private static func numbered(_ count: Int) -> [String] {
        (0..<count).map { "line \($0)" }
    }

    private static func text(_ lines: [String]) -> String {
        lines.map { $0 + "\n" }.joined()
    }

    /// 300 行の中で 50、120、200 行目を変え、100 行目の前に 2 行を足した差分（変更は 4 つ）
    private static func longChange() async throws -> DiffViewContent {
        let old = numbered(300)
        var new = old
        for line in [50, 120, 200] {
            new[line] = "changed \(line)"
        }
        new.insert(contentsOf: ["inserted 1", "inserted 2"], at: 100)
        return try await DiffViewContent.make(title: "long.txt", old: text(old), new: text(new))
    }

    /// 3 行の小さな差分。2 行目を変え、末尾に 1 行を足す
    private static func smallChange() async throws -> DiffViewContent {
        try await DiffViewContent.make(title: "a.txt", old: "alpha\nbeta\ngamma\n", new: "alpha\nBETA\ngamma\ndelta\n")
    }

    private static func finderItem(_ action: NSTextFinder.Action) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "")
        item.tag = action.rawValue
        return item
    }

    // MARK: - 次・前の変更

    /// 見えている先頭から次の変更へ順に移り、変更の行を選ぶ。最後の変更の次と最初の変更の前はファイルの端（false）
    @Test func movingThroughChangesSelectsTheirRows() async throws {
        let fixture = Fixture(try await Self.longChange())
        defer { fixture.close() }
        let changes = fixture.rows.changeRows
        #expect(changes.count == 4)

        for change in changes {
            #expect(fixture.controller.moveToChange(.next))
            #expect(fixture.table.selectedRowIndexes == IndexSet(integersIn: change))
        }
        #expect(!fixture.controller.moveToChange(.next))
        #expect(fixture.table.selectedRowIndexes == IndexSet(integersIn: changes[3]))

        for change in changes.reversed().dropFirst() {
            #expect(fixture.controller.moveToChange(.previous))
            #expect(fixture.table.selectedRowIndexes == IndexSet(integersIn: change))
        }
        #expect(!fixture.controller.moveToChange(.previous))
    }

    /// 移った変更は見える範囲に入る（スクロールする）
    @Test func movingScrollsTheChangeIntoView() async throws {
        let fixture = Fixture(try await Self.longChange())
        defer { fixture.close() }
        fixture.controller.revealChange(.last)
        let last = try #require(fixture.rows.changeRows.last)
        #expect(fixture.table.selectedRowIndexes == IndexSet(integersIn: last))
        #expect(fixture.table.visibleRect.contains(fixture.table.rect(ofRow: last.lowerBound)))

        fixture.controller.revealChange(.first)
        let first = try #require(fixture.rows.changeRows.first)
        #expect(fixture.table.visibleRect.contains(fixture.table.rect(ofRow: first.lowerBound)))
    }

    /// 選択がなければ、見えている先頭の行が基準になる
    @Test func withoutSelectionTheVisibleTopIsTheReference() async throws {
        let fixture = Fixture(try await Self.longChange())
        defer { fixture.close() }
        let changes = fixture.rows.changeRows
        // 2 つ目の変更の先頭を見える範囲の上端にする
        fixture.controller.scrollView.contentView.scroll(to: NSPoint(x: 0, y: fixture.table.rect(ofRow: changes[1].lowerBound).minY))
        fixture.controller.scrollView.reflectScrolledClipView(fixture.controller.scrollView.contentView)
        #expect(fixture.controller.visibleRowRange?.lowerBound == changes[1].lowerBound)
        #expect(fixture.controller.changeTarget(.next) == 1)
        #expect(fixture.controller.changeTarget(.previous) == 0)
    }

    // MARK: - 文字の選択とコピー

    /// 文字の選択は 1 つの列の文字を写し、行の選択を外す
    @Test func textSelectionCopiesOneSide() async throws {
        let fixture = Fixture(try await Self.smallChange())
        defer { fixture.close() }
        let rows = fixture.rows.rows
        let first = try #require(rows.firstIndex(of: .context(old: 0, new: 0)))
        let last = try #require(rows.firstIndex(of: .pair(old: nil, new: 3)))
        fixture.table.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)

        fixture.controller.selectText(DiffTextSelection(
            column: .right, anchor: DiffTextPosition(row: first, offset: 2), head: DiffTextPosition(row: last, offset: 3)
        ))
        #expect(fixture.table.selectedRowIndexes.isEmpty)
        #expect(fixture.controller.copiedText() == "pha\nBETA\ngamma\ndel")
        #expect(fixture.controller.validateMenuItem(NSMenuItem(title: "", action: #selector(NSText.copy(_:)), keyEquivalent: "")))

        // 行を選ぶと文字の選択は外れる
        fixture.table.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        #expect(fixture.controller.textSelection == nil)
    }

    /// 行の選択は、最後にクリックした列の本文を行ごとに写す（なければ並列では右）。詰め行は飛ばす
    @Test func rowSelectionCopiesTheClickedColumn() async throws {
        let fixture = Fixture(try await Self.smallChange())
        defer { fixture.close() }
        let rows = fixture.rows.rows
        let changed = IndexSet([
            try #require(rows.firstIndex(of: .pair(old: 1, new: 1))), try #require(rows.firstIndex(of: .pair(old: nil, new: 3))),
        ])
        let copy = NSMenuItem(title: "", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        #expect(!fixture.controller.validateMenuItem(copy))
        #expect(fixture.controller.copiedText() == nil)

        fixture.table.selectRowIndexes(changed, byExtendingSelection: false)
        #expect(fixture.controller.validateMenuItem(copy))
        #expect(fixture.controller.copiedText() == "BETA\ndelta\n")
        fixture.controller.lastClickedColumn = .left
        #expect(fixture.controller.copiedText() == "beta\n")
        #expect(fixture.controller.selectedDiffRows == [.pair(old: 1, new: 1), .pair(old: nil, new: 3)])
    }

    /// インライン表示は本文の列だけ
    @Test func inlineRowSelectionCopiesTheBody() async throws {
        let fixture = Fixture(try await Self.smallChange(), layout: .inline)
        defer { fixture.close() }
        fixture.table.selectRowIndexes(IndexSet(integersIn: 0..<fixture.rows.rows.count), byExtendingSelection: false)
        fixture.controller.lastClickedColumn = .right
        let selectable = fixture.table.selectedRowIndexes
        let expected = selectable.compactMap { fixture.rows.rows[$0].line(in: .left, layout: .inline) }
            .map { DiffRowText.text(of: $0, oldLines: fixture.controller.content.oldLines, newLines: fixture.controller.content.newLines) + "\n" }
            .joined()
        #expect(fixture.controller.copiedText() == expected)
    }

    /// 展開とレイアウトの切り替えで行が変わると、文字の選択を外す
    @Test func changingRowsClearsTheTextSelection() async throws {
        let fixture = Fixture(try await Self.longChange())
        defer { fixture.close() }
        let selection = DiffTextSelection(column: .left, anchor: DiffTextPosition(row: 3, offset: 0), head: DiffTextPosition(row: 3, offset: 2))
        fixture.controller.selectText(selection)
        #expect(fixture.controller.textSelection == selection)
        let gap = try #require(fixture.rows.rows.compactMap { row -> DiffGap? in
            if case .collapsed(let gap) = row { gap } else { nil }
        }.first)
        fixture.controller.expand(gap, .all)
        #expect(fixture.controller.textSelection == nil)

        fixture.controller.selectText(selection)
        fixture.controller.layout = .inline
        #expect(fixture.controller.textSelection == nil)
    }

    /// 上の折りたたみを展開して行が挿入されても、読み直されずに残ったセルは、選択を描く行の番号を表に尋ねる
    @Test func retainedCellsUseTheirCurrentRowAfterExpanding() async throws {
        let fixture = Fixture(try await Self.longChange(), size: NSSize(width: 800, height: 900))
        defer { fixture.close() }
        let first = try #require(fixture.rows.changeRows.first)
        let cell = try #require(fixture.controller.lineCell(atRow: first.lowerBound))
        #expect(cell.currentRow == first.lowerBound)
        let gap = try #require(fixture.rows.rows.compactMap { row -> DiffGap? in
            if case .collapsed(let gap) = row, gap.region == 0 { gap } else { nil }
        }.first)
        fixture.controller.expand(gap, .up)
        let moved = try #require(fixture.rows.changeRows.first).lowerBound
        #expect(moved > first.lowerBound)
        for row in fixture.controller.visibleRowRange ?? 0..<0 {
            guard let visible = fixture.controller.lineCell(atRow: row) else { continue }
            #expect(visible.currentRow == row)
        }
    }

    /// 本文の欄の点は文字の位置になる。行番号と記号の欄、詰め行は本文の欄でない
    @Test func pointsInTheTextAreaMapToOffsets() async throws {
        let fixture = Fixture(try await Self.smallChange())
        defer { fixture.close() }
        let rows = fixture.rows.rows
        let pair = try #require(rows.firstIndex(of: .pair(old: 1, new: 1)))
        let filler = try #require(rows.firstIndex(of: .pair(old: nil, new: 3)))
        let context = fixture.controller.renderContext
        let frame = fixture.table.frameOfCell(atColumn: 0, row: pair)
        let local = NSRect(origin: .zero, size: frame.size)
        let origin = context.textOrigin(.right, in: local)
        let x = frame.minX + origin + context.x(ofOffset: 2, in: "BETA") + 1
        let point = NSPoint(x: x, y: frame.midY)
        #expect(fixture.controller.isTextHit(point, row: pair, column: .right))
        #expect(fixture.controller.textPosition(at: point, column: .right) == DiffTextPosition(row: pair, offset: 2))
        // 行番号の欄
        #expect(!fixture.controller.isTextHit(NSPoint(x: frame.minX + 2, y: frame.midY), row: pair, column: .left))
        // 詰め行の左
        let fillerFrame = fixture.table.frameOfCell(atColumn: 0, row: filler)
        let leftText = context.textArea(.left, in: NSRect(origin: .zero, size: fillerFrame.size))
        #expect(!fixture.controller.isTextHit(NSPoint(x: fillerFrame.minX + leftText.midX, y: fillerFrame.midY), row: filler, column: .left))
        // 表の外は先頭と、最後の行の末尾
        #expect(fixture.controller.textPosition(at: NSPoint(x: x, y: -10), column: .right) == DiffTextPosition(row: 0, offset: 0))
    }

    // MARK: - スクローラの横の印

    @Test func overviewMarksFollowChanges() async throws {
        let fixture = Fixture(try await Self.longChange())
        defer { fixture.close() }
        let marks = fixture.controller.changeOverview.marks
        #expect(marks.count == 4)
        // 100 行目の前の挿入は追加だけ、ほかは置き換え
        #expect(marks.map(\.kind) == [.modified, .added, .modified, .modified])
        #expect(marks.allSatisfy { $0.range.lowerBound >= 0 && $0.range.upperBound <= 1 })
        #expect(zip(marks, marks.dropFirst()).allSatisfy { $0.range.lowerBound < $1.range.lowerBound })
        #expect(fixture.controller.changeOverview.isAccessibilityElement() == false)

        // 展開で行の数が変わると印の位置も変わる
        let gap = try #require(fixture.rows.rows.compactMap { row -> DiffGap? in
            if case .collapsed(let gap) = row { gap } else { nil }
        }.first)
        fixture.controller.expand(gap, .all)
        #expect(fixture.controller.changeOverview.marks != marks)
        #expect(fixture.controller.changeOverview.marks.count == 4)
    }

    @Test func overviewMarkKinds() {
        let changes = [
            LineChange(old: 0..<0, new: 0..<1), LineChange(old: 3..<4, new: 4..<4), LineChange(old: 6..<7, new: 6..<8),
        ]
        let marks = DiffChangeOverviewView.marks(changeRows: [2..<3, 5..<6, 8..<10], changes: changes, rowCount: 10)
        #expect(marks.map(\.kind) == [.added, .removed, .modified])
        #expect(marks.map(\.range) == [0.2...0.3, 0.5...0.6, 0.8...1.0])
        #expect(DiffChangeOverviewView.marks(changeRows: [], changes: [], rowCount: 0).isEmpty)
    }

    // MARK: - 検索

    /// 検索の文字列は行の片側ごとの区間で、一致を選ぶと文字の選択になる
    @Test func findClientMapsRangesToTextSelection() async throws {
        let fixture = Fixture(try await Self.smallChange())
        defer { fixture.close() }
        let client = fixture.controller.findClient
        let rows = fixture.rows.rows
        let pair = try #require(rows.firstIndex(of: .pair(old: 1, new: 1)))
        // alpha alpha beta BETA gamma gamma delta
        #expect(client.stringLength() == 33)
        var range = NSRange()
        var boundary: ObjCBool = false
        #expect(client.string(at: 15, effectiveRange: &range, endsWithSearchBoundary: &boundary) == "BETA")
        #expect(range == NSRange(location: 14, length: 4))
        #expect(boundary.boolValue)

        client.selectedRanges = [NSValue(range: NSRange(location: 15, length: 2))]
        #expect(fixture.controller.textSelection == DiffTextSelection(
            column: .right, anchor: DiffTextPosition(row: pair, offset: 1), head: DiffTextPosition(row: pair, offset: 3)
        ))
        #expect(client.firstSelectedRange == NSRange(location: 15, length: 2))
        #expect(fixture.controller.copiedText() == "ET")
        // 見えている行の範囲と、一致の矩形（行のセルの中）
        #expect(client.visibleCharacterRanges.first?.rangeValue == NSRange(location: 0, length: 33))
        let rect = try #require(client.rects(forCharacterRange: NSRange(location: 15, length: 2))?.first?.rectValue)
        let cell = try #require(fixture.controller.lineCell(atRow: pair))
        #expect(cell.bounds.contains(NSPoint(x: rect.midX, y: rect.midY)))
        #expect(rect.minX > cell.bounds.midX)
        var contentRange = NSRange()
        #expect(client.contentView(at: 15, effectiveCharacterRange: &contentRange) === cell)
        #expect(contentRange == NSRange(location: 14, length: 4))
    }

    /// 行が変わると文字列を作り直す
    @Test func findClientFollowsLayoutChanges() async throws {
        let fixture = Fixture(try await Self.smallChange())
        defer { fixture.close() }
        #expect(fixture.controller.findClient.stringLength() == 33)
        fixture.controller.layout = .inline
        // alpha beta BETA gamma delta
        #expect(fixture.controller.findClient.stringLength() == 23)
    }

    /// 検索の項目は差分ビューが受け、置換は無効（編集できない）。検索バーを隠す操作は検索ペーストボードに書かない
    @Test func findCommandsAreHandledByTheDiffView() async throws {
        let fixture = Fixture(try await Self.smallChange())
        defer { fixture.close() }
        #expect(fixture.window.makeFirstResponder(fixture.table))
        var responder: NSResponder? = fixture.window.firstResponder
        let action = #selector(NSResponder.performTextFinderAction(_:))
        while let current = responder, !current.responds(to: action) {
            responder = current.nextResponder
        }
        #expect(responder === fixture.controller)
        #expect(fixture.controller.validateMenuItem(Self.finderItem(.showFindInterface)))
        #expect(!fixture.controller.validateMenuItem(Self.finderItem(.showReplaceInterface)))

        let changeCount = NSPasteboard(name: .find).changeCount
        fixture.controller.performTextFinderAction(Self.finderItem(.hideFindInterface))
        #expect(!fixture.controller.scrollView.isFindBarVisible)
        #expect(NSPasteboard(name: .find).changeCount == changeCount)
    }

    // MARK: - メニュー

    /// 表示メニューの移動の項目。受け手はワークスペースのウィンドウ（target なし）で、⌃⌥⌘ と矢印
    @Test func viewMenuHasChangeNavigation() throws {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let viewMenu = try #require(mainMenu.menu.items[3].submenu)
        let expected: [(action: Selector, key: Int, title: String)] = [
            (#selector(WorkspaceWindowController.showNextChange(_:)), NSDownArrowFunctionKey, DiffPresentation.nextChangeTitle),
            (#selector(WorkspaceWindowController.showPreviousChange(_:)), NSUpArrowFunctionKey, DiffPresentation.previousChangeTitle),
            (#selector(WorkspaceWindowController.showNextChangedFile(_:)), NSRightArrowFunctionKey, DiffPresentation.nextFileTitle),
            (#selector(WorkspaceWindowController.showPreviousChangedFile(_:)), NSLeftArrowFunctionKey, DiffPresentation.previousFileTitle),
        ]
        let layout = try #require(viewMenu.items.firstIndex { $0.action == #selector(DiffViewController.toggleDiffLayout(_:)) })
        for (offset, entry) in expected.enumerated() {
            let item = viewMenu.items[layout + 2 + offset]
            #expect(item.action == entry.action)
            #expect(item.title == entry.title)
            #expect(item.keyEquivalent == String(Character(UnicodeScalar(UInt16(entry.key))!)))
            #expect(item.keyEquivalentModifierMask == [.command, .option, .control])
            #expect(item.target == nil)
        }
        #expect(viewMenu.items[layout + 1].isSeparatorItem)
    }

    // MARK: - 読み上げ

    @Test func changePositionAnnouncement() {
        let text = DiffPresentation.changePosition(3, of: 7)
        #expect(text.contains("3"))
        #expect(text.contains("7"))
    }
}
