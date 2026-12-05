import AppKit
import DiffCore
import WorkspaceKit

/// 差分ビューの、選んだ変更のステージ、アンステージ、破棄（T46。設計書 8.2 の「ステージ、アンステージ、破棄」。仕様 DF-15、GIT-03）。
///
/// ハンク見出しのボタンと表のコンテキストメニューを持ち、選んだ変更（`IndexEdit.Selection`）を受け手（差分のタブ）に渡す。
/// git には触れない
extension DiffViewController: NSMenuDelegate {
    /// 行の変更の選択。変更の行（ハンク見出しはハンクのすべての変更）がなければ nil
    func lineSelection(ofRows indexes: IndexSet) -> IndexEdit.Selection? {
        let selected = indexes.compactMap { rows.rows.indices.contains($0) ? rows.rows[$0] : nil }
        let selection = IndexEdit.Selection(rows: selected, in: content.diff.lines)
        return selection.old.isEmpty && selection.new.isEmpty ? nil : selection
    }

    /// 選んだ行の変更（「ソース管理」のメニューが使う）。変更の行を選んでいなければ nil
    var selectedLineSelection: IndexEdit.Selection? {
        lineSelection(ofRows: tableView.selectedRowIndexes)
    }

    /// ハンク見出しの行のハンクのすべての変更。ハンク見出しでなければ nil
    func selection(forHunkAt row: Int) -> IndexEdit.Selection? {
        guard rows.rows.indices.contains(row), case .hunkHeader = rows.rows[row] else { return nil }
        return lineSelection(ofRows: IndexSet(integer: row))
    }

    /// コンテキストメニューの対象。右クリックした行が選択の中ならその選択、外ならその行（ハンク見出しならそのハンク）
    func contextLineSelection(clickedRow row: Int) -> IndexEdit.Selection? {
        guard row >= 0 else { return nil }
        let selected = tableView.selectedRowIndexes
        return lineSelection(ofRows: selected.contains(row) ? selected : IndexSet(integer: row))
    }

    /// ハンク見出しのボタン。ハンクのすべての変更に操作をする
    func performLineOperation(_ operation: DiffLineOperation, onHunk hunk: DiffHunk) {
        let changes = content.diff.lines.changes
        guard hunk.changes.upperBound <= changes.count else { return }
        performLineOperation(operation, on: IndexEdit.Selection(changes: changes[hunk.changes]))
    }

    func performLineOperation(_ operation: DiffLineOperation, on selection: IndexEdit.Selection) {
        guard let delegate = lineOperationDelegate, lineOperations.contains(operation),
              delegate.diffView(self, canPerform: operation)
        else {
            NSSound.beep()
            return
        }
        delegate.diffView(self, perform: operation, selection: selection)
    }

    // MARK: - コンテキストメニュー

    /// 表のコンテキストメニュー。出す操作もコメントもなければ出さない
    func updateTableMenu() {
        if lineOperations.isEmpty, !commentsEnabled {
            tableView.menu = nil
        } else if tableView.menu == nil {
            let menu = NSMenu()
            menu.delegate = self
            tableView.menu = menu
        }
    }

    /// 開くたびに、出す操作とコメントの項目を作り直す。どちらもなければ空（メニューを出さない）
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let event = NSApp.currentEvent, event.window === tableView.window {
            let point = tableView.convert(event.locationInWindow, from: nil)
            contextMenuColumn = renderContext.column(atX: point.x, width: tableView.bounds.width)
        } else {
            contextMenuColumn = lastClickedColumn
        }
        defer { addCommentMenuItem(to: menu) }
        for operation in lineOperations {
            let item = NSMenuItem(
                title: DiffLineOperationPresentation.menuTitle(operation),
                action: #selector(performLineOperationFromMenu(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = DiffLineOperation.allCases.firstIndex(of: operation)
            menu.addItem(item)
        }
    }

    @objc func performLineOperationFromMenu(_ sender: NSMenuItem) {
        guard let operation = Self.lineOperation(of: sender), let selection = contextLineSelection(clickedRow: tableView.clickedRow) else { return }
        performLineOperation(operation, on: selection)
    }

    func validateLineOperationItem(_ item: NSMenuItem) -> Bool {
        guard let operation = Self.lineOperation(of: item), lineOperations.contains(operation),
              contextLineSelection(clickedRow: tableView.clickedRow) != nil
        else { return false }
        return lineOperationDelegate?.diffView(self, canPerform: operation) ?? false
    }

    private static func lineOperation(of item: NSMenuItem) -> DiffLineOperation? {
        guard let index = item.representedObject as? Int, DiffLineOperation.allCases.indices.contains(index) else { return nil }
        return DiffLineOperation.allCases[index]
    }
}
