import AppKit
import DiffCore

/// 差分ビューの移動、選択、コピー、検索（T45。設計書 8.2 の「移動、選択、コピー、検索」。仕様 DF-06、NFR-09）
extension DiffViewController {
    /// 内容を出した後に見せる変更
    enum ChangeLanding: Equatable {
        case first
        case last
    }

    // MARK: - 行が変わるとき

    /// 行を組み立て直す前。検索に文字列が変わることを知らせ、文字の選択を外す（行の番号が指すものが変わるため）
    func rowsWillChange() {
        if isViewLoaded {
            textFinder.noteClientStringWillChange()
        }
        renderContext.textSelection = nil
    }

    /// 行を組み立て直した後。検索の文字列とスクローラの横の印を作り直す
    func rowsDidChange() {
        findClient.invalidate()
        updateChangeOverview()
    }

    func updateChangeOverview() {
        changeOverview.marks = DiffChangeOverviewView.marks(
            changeRows: rows.changeRows, changes: content.diff.lines.changes, rowCount: rows.rows.count
        )
    }

    /// 帯のクリック。その位置の行を見える範囲の中央に出す
    func scrollToFraction(_ fraction: Double) {
        guard !rows.rows.isEmpty else { return }
        let row = min(max(Int(fraction * Double(rows.rows.count)), 0), rows.rows.count - 1)
        let visible = scrollView.contentView.bounds
        let maxY = max(tableView.bounds.height - visible.height, 0)
        let y = min(max(tableView.rect(ofRow: row).midY - visible.height / 2, 0), maxY)
        scrollView.contentView.scroll(to: NSPoint(x: visible.minX, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - 選択（T46 も使う）

    /// 選んでいる行（行の選択）。T46 の行範囲のステージなどが使う
    var selectedDiffRows: [DiffRow] {
        tableView.selectedRowIndexes.compactMap { rows.rows.indices.contains($0) ? rows.rows[$0] : nil }
    }

    /// 参照に使う行（エージェントに選択範囲を追加する。T66）。行の選択があればその行、なければ文字の選択にかかる行
    var referencedDiffRows: [DiffRow] {
        if !tableView.selectedRowIndexes.isEmpty { return selectedDiffRows }
        guard let selection = renderContext.textSelection, let range = AgentSelectionLines.tableRows(of: selection) else { return [] }
        return range.compactMap { rows.rows.indices.contains($0) ? rows.rows[$0] : nil }
    }

    /// 文字の選択を置き換え、見えている行を描き直す
    func setTextSelection(_ selection: DiffTextSelection?) {
        guard selection != renderContext.textSelection else { return }
        renderContext.textSelection = selection
        redrawVisibleRows()
    }

    /// 検索の一致などから文字の選択にする。行の選択は外す
    func selectText(_ selection: DiffTextSelection) {
        lastClickedColumn = selection.column
        if !tableView.selectedRowIndexes.isEmpty {
            tableView.deselectAll(nil)
        }
        setTextSelection(selection)
    }

    /// 見えている行の範囲
    var visibleRowRange: Range<Int>? {
        guard isViewLoaded else { return nil }
        let visible = tableView.rows(in: tableView.visibleRect)
        let end = min(visible.location + visible.length, rows.rows.count)
        return visible.length > 0 && visible.location < end ? visible.location..<end : nil
    }

    /// 見えている行のセル（検索の印を描く）。見えていなければ nil
    func lineCell(atRow row: Int) -> DiffLineCellView? {
        guard let visible = visibleRowRange, visible.contains(row) else { return nil }
        return tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? DiffLineCellView
    }

    /// 文字の選択を見える位置へスクロールする（行は縦に、本文の位置は横のずれで）。
    /// 折り返している間は、選択の先頭を含む折り返した行（同じ行で終わる選択はその終わりの行まで）を縦に見せる。
    /// 行が見える範囲より高くても、一致した箇所が見えるようにするため
    func scrollTextToVisible(_ selection: DiffTextSelection) {
        guard rows.rows.indices.contains(selection.start.row) else { return }
        if wrapsLines {
            tableView.scrollToVisible(wrappedTextRect(of: selection))
            return
        }
        tableView.scrollRowToVisible(selection.start.row)
        guard let reference = rows.rows[selection.start.row].line(in: selection.column, layout: layout) else { return }
        let text = DiffRowText.text(of: reference, oldLines: content.oldLines, newLines: content.newLines)
        let startX = renderContext.x(ofOffset: selection.start.offset, in: text)
        let endX = selection.end.row == selection.start.row ? renderContext.x(ofOffset: selection.end.offset, in: text) : startX
        let width = renderContext.textWidth(inRowWidth: tableView.bounds.width) - 4
        let margin: CGFloat = 20
        if startX < renderContext.horizontalOffset {
            setHorizontalOffset(startX - margin)
        } else if endX > renderContext.horizontalOffset + width {
            setHorizontalOffset(min(endX - width + margin, startX - margin))
        }
    }

    /// 選択の先頭から、同じ行の中の終わりまでの折り返した行の帯（表の座標。幅は行の全体）。T79
    func wrappedTextRect(of selection: DiffTextSelection) -> NSRect {
        let row = selection.start.row
        let rowRect = tableView.rect(ofRow: row)
        guard let reference = rows.rows[row].line(in: selection.column, layout: layout) else { return rowRect }
        let text = DiffRowText.text(of: reference, oldLines: content.oldLines, newLines: content.newLines)
        let lines = renderContext.visualLines(of: text, reference: reference)
        let first = DiffRenderContext.lineIndex(ofOffset: selection.start.offset, in: lines)
        let last = selection.end.row == row ? DiffRenderContext.lineIndex(ofOffset: selection.end.offset, in: lines) : first
        let top = renderContext.lineBand(first, of: text, lineCount: lines.count, in: rowRect)
        let bottom = renderContext.lineBand(max(last, first), of: text, lineCount: lines.count, in: rowRect)
        return NSRect(x: rowRect.minX, y: top.minY, width: rowRect.width, height: bottom.maxY - top.minY)
    }

    // MARK: - マウスでの文字の選択

    /// 本文の欄のクリックを文字の選択にする（true）。行番号と記号の欄、詰め行、見出しなら行の選択に任せる（false）
    func handleMouseDown(_ event: NSEvent) -> Bool {
        let point = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: point)
        let column = renderContext.column(atX: point.x - tableView.frameOfCell(atColumn: 0, row: max(row, 0)).minX, width: tableView.bounds.width)
        lastClickedColumn = column
        guard row >= 0, isTextHit(point, row: row, column: column) else {
            setTextSelection(nil)
            return false
        }
        view.window?.makeFirstResponder(tableView)
        if !tableView.selectedRowIndexes.isEmpty {
            tableView.deselectAll(nil)
        }
        let position = textPosition(at: point, column: column)
        var anchor = position
        var head = position
        if event.modifierFlags.contains(.shift), let current = renderContext.textSelection, current.column == column {
            anchor = current.anchor
        } else if event.clickCount == 2, let word = wordRange(at: position, column: column) {
            anchor.offset = word.lowerBound
            head.offset = word.upperBound
        } else if event.clickCount >= 3 {
            anchor.offset = 0
            head.offset = lineText(row: row, column: column).utf16.count
        }
        setTextSelection(DiffTextSelection(column: column, anchor: anchor, head: head))
        trackTextSelection(column: column, anchor: anchor)
        return true
    }

    /// 本文の欄の点か
    func isTextHit(_ point: NSPoint, row: Int, column: DiffColumn) -> Bool {
        guard rows.rows.indices.contains(row), rows.rows[row].line(in: column, layout: layout) != nil else { return false }
        let frame = tableView.frameOfCell(atColumn: 0, row: row)
        let area = renderContext.textArea(column, in: NSRect(origin: .zero, size: frame.size))
        let x = point.x - frame.minX
        return x >= area.minX && x < area.maxX
    }

    /// 表の点の、列の中の文字の位置。表の上の外は先頭、下の外は最後の行の末尾
    func textPosition(at point: NSPoint, column: DiffColumn) -> DiffTextPosition {
        guard !rows.rows.isEmpty else { return DiffTextPosition(row: 0, offset: 0) }
        let row = tableView.row(at: NSPoint(x: max(point.x, 0), y: point.y))
        guard row >= 0 else {
            if point.y < 0 { return DiffTextPosition(row: 0, offset: 0) }
            let last = rows.rows.count - 1
            return DiffTextPosition(row: last, offset: lineText(row: last, column: column).utf16.count)
        }
        let text = lineText(row: row, column: column)
        let frame = tableView.frameOfCell(atColumn: 0, row: row)
        let origin = renderContext.textOrigin(column, in: NSRect(origin: .zero, size: frame.size))
        // 折り返した行は y から決め、その行の中で x を変換する（T79）
        let lines = renderContext.visualLines(of: text, reference: rows.rows[row].line(in: column, layout: layout))
        let index = renderContext.lineIndex(atY: point.y - frame.minY, of: text, lineCount: lines.count)
        return DiffTextPosition(row: row, offset: renderContext.offset(atX: point.x - frame.minX - origin, in: text, line: lines[index]))
    }

    /// 行の列の本文。本文のない行は空
    func lineText(row: Int, column: DiffColumn) -> String {
        guard rows.rows.indices.contains(row), let reference = rows.rows[row].line(in: column, layout: layout) else { return "" }
        return DiffRowText.text(of: reference, oldLines: content.oldLines, newLines: content.newLines)
    }

    private func wordRange(at position: DiffTextPosition, column: DiffColumn) -> Range<Int>? {
        let text = lineText(row: position.row, column: column)
        let length = text.utf16.count
        guard length > 0 else { return nil }
        let range = NSAttributedString(string: text).doubleClick(at: min(position.offset, length - 1))
        return Range(range)
    }

    /// ボタンを離すまでドラッグを追い、同じ列の中で選択を伸ばす
    private func trackTextSelection(column: DiffColumn, anchor: DiffTextPosition) {
        guard let window = tableView.window else { return }
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking) { [weak self] event, stop in
            guard let self, let event, event.type == .leftMouseDragged else {
                stop.pointee = true
                return
            }
            self.tableView.autoscroll(with: event)
            let point = self.tableView.convert(event.locationInWindow, from: nil)
            self.setTextSelection(DiffTextSelection(column: column, anchor: anchor, head: self.textPosition(at: point, column: column)))
        }
    }

    // MARK: - コピー

    /// 文字の選択か行の選択があるか（コピーの有効・無効）
    var hasCopyableSelection: Bool {
        if let selection = renderContext.textSelection, !selection.isEmpty { return true }
        return !tableView.selectedRowIndexes.isEmpty
    }

    /// コピーする文字。文字の選択があればその文字、なければ選んだ行の本文（列は最後にクリックした列）。どちらもなければ nil
    func copiedText() -> String? {
        if let selection = renderContext.textSelection, !selection.isEmpty {
            return DiffRowText.text(of: selection, rows: rows.rows, layout: layout, oldLines: content.oldLines, newLines: content.newLines)
        }
        let selected = tableView.selectedRowIndexes
        guard !selected.isEmpty else { return nil }
        let column: DiffColumn = layout == .inline ? .left : lastClickedColumn ?? .right
        return DiffRowText.text(ofRows: selected, column: column, in: rows.rows, layout: layout, oldLines: content.oldLines, newLines: content.newLines)
    }

    /// 編集 > コピー
    @objc(copy:) func copySelection(_ sender: Any?) {
        guard let text = copiedText() else {
            NSSound.beep()
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - 次・前の変更（DF-06）

    /// 次・前の変更の基準。行の選択、文字の選択、見えている先頭の行の順
    var navigationPosition: Range<Int>? {
        let selected = tableView.selectedRowIndexes
        if let first = selected.first, let last = selected.last {
            return first..<(last + 1)
        }
        if let selection = renderContext.textSelection {
            return selection.start.row..<(selection.end.row + 1)
        }
        return visibleRowRange.map { $0.lowerBound..<$0.lowerBound }
    }

    /// 移る先の変更の番号。nil はファイルの端
    func changeTarget(_ direction: DiffNavigationDirection) -> Int? {
        DiffChangeNavigation.target(in: rows.changeRows, direction: direction, from: navigationPosition)
    }

    /// 次・前の変更へ移る。ファイルの端なら false
    @discardableResult
    func moveToChange(_ direction: DiffNavigationDirection) -> Bool {
        guard let index = changeTarget(direction) else { return false }
        showChange(at: index)
        return true
    }

    /// 最初か最後の変更を見せる（次・前のファイルへ移った後）
    func revealChange(_ landing: ChangeLanding) {
        guard !rows.changeRows.isEmpty else { return }
        showChange(at: landing == .first ? 0 : rows.changeRows.count - 1)
    }

    /// 変更の行を選び、見える位置へスクロールし、VoiceOver に何番目の変更かを知らせる
    func showChange(at index: Int) {
        loadViewIfNeeded()
        let range = rows.changeRows[index]
        setTextSelection(nil)
        tableView.selectRowIndexes(IndexSet(integersIn: range), byExtendingSelection: false)
        if scrollView.contentView.bounds.height > 0 {
            scrollToReveal(range)
        } else {
            pendingRevealRows = range
        }
        NSAccessibility.post(
            element: tableView,
            notification: .announcementRequested,
            userInfo: [
                .announcement: DiffPresentation.changePosition(index + 1, of: rows.changeRows.count),
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    /// 行の範囲を見せる。全体が見えていなければ、先頭が見える範囲の上から 4 分の 1 に来るようにする
    func scrollToReveal(_ range: Range<Int>) {
        guard !range.isEmpty, rows.rows.indices.contains(range.lowerBound), rows.rows.indices.contains(range.upperBound - 1) else { return }
        let first = tableView.rect(ofRow: range.lowerBound)
        let target = first.union(tableView.rect(ofRow: range.upperBound - 1))
        let visible = scrollView.contentView.bounds
        guard visible.height > 0 else { return }
        if target.minY >= visible.minY, target.maxY <= visible.maxY { return }
        let maxY = max(tableView.bounds.height - visible.height, 0)
        let y = min(max(first.minY - visible.height / 4, 0), maxY)
        scrollView.contentView.scroll(to: NSPoint(x: visible.minX, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - 検索

    /// メニューの項目のタグの検索の操作
    static func textFinderAction(of sender: Any?) -> NSTextFinder.Action? {
        guard let tag = (sender as? any NSValidatedUserInterfaceItem)?.tag else { return nil }
        return NSTextFinder.Action(rawValue: tag)
    }

    /// 編集 > 検索 の検索の項目（タグに `NSTextFinder.Action`）
    override func performTextFinderAction(_ sender: Any?) {
        guard let action = Self.textFinderAction(of: sender) else { return }
        textFinder.performAction(action)
    }
}
