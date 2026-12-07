import AppKit
import DiffCore

/// 差分ビューのレビューコメントの行（T71。設計書 8.2 の「コメントの行」。仕様 RV-02、DF-16。計画 3 の M13）。
///
/// 差分のタブが渡したコメント（`setComments(_:)`）と書き始めたばかりのコメントを、行モデルに差し込んで出す。
/// 下書きを足す、直す、消すのは受け手（差分のタブ）に任せる
extension DiffViewController {
    // MARK: - 行

    /// 行に差し込むコメントの場所。渡されたコメント（作った順）の後に、書き始めたばかりのコメント
    var commentAnchors: [DiffCommentAnchor] {
        (commentItems + (commentComposer.map { [$0] } ?? [])).map {
            DiffCommentAnchor(id: $0.id, side: $0.side, line: $0.lines.upperBound)
        }
    }

    /// 識別子のコメント（書き始めたばかりのものを含む）
    func commentItem(_ id: Int) -> DiffCommentItem? {
        id == DiffCommentItem.composerID ? commentComposer : commentItems.first { $0.id == id }
    }

    /// コメントの行の位置
    func commentRow(_ id: Int) -> Int? {
        rows.rows.firstIndex(of: .comment(id))
    }

    /// 出すコメントを置き換える（差分のタブから）。消えたコメントの入力は捨てる
    func setComments(_ items: [DiffCommentItem]) {
        guard items != commentItems else { return }
        let previous = Dictionary(commentItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = Set(items.map(\.id))
        for id in previous.keys where !ids.contains(id) {
            commentDrafts[id] = nil
            commentHeights[id] = nil
        }
        let changed = Set(items.compactMap { item in
            previous[item.id].flatMap { $0 != item ? item.id : nil }
        })
        commentItems = items
        reloadComments(changed: changed)
    }

    /// 書いている途中の入力（書き始めたばかりのコメントと、直している途中の本文）を取り出し、行から外す。
    /// 比較を切り替えるとき、差分のタブが元の比較のものとして預かる（別の比較に付けないため）
    func takeCommentInput() -> DiffCommentInput {
        let input = DiffCommentInput(composer: commentComposer, drafts: commentDrafts)
        guard !input.isEmpty else { return input }
        let changed = Set(commentDrafts.keys)
        commentComposer = nil
        commentDrafts = [:]
        reloadComments(changed: changed)
        return input
    }

    /// 預けていた入力を戻す（同じ比較に戻ったとき）。今のコメントにない、直している途中の本文は捨てる
    func restoreCommentInput(_ input: DiffCommentInput) {
        guard !input.isEmpty else { return }
        let ids = Set(commentItems.map(\.id))
        if let composer = input.composer, commentComposer == nil {
            commentComposer = composer
        }
        for (id, text) in input.drafts where ids.contains(id) || (id == DiffCommentItem.composerID && commentComposer != nil) {
            commentDrafts[id] = text
        }
        reloadComments(changed: Set(commentDrafts.keys))
    }

    /// コメントを差し込み直す。`changed` のコメントの行は描き直して高さを測り直す
    func reloadComments(changed: Set<Int>) {
        for id in changed {
            commentHeights[id] = nil
        }
        rowsWillChange()
        apply(makeRows(for: content.diff, layout: layout))
        rowsDidChange()
        guard isViewLoaded else { return }
        redrawVisibleRows()
        let indexes = IndexSet(changed.compactMap(commentRow))
        if !indexes.isEmpty {
            tableView.noteHeightOfRows(withIndexesChanged: indexes)
            tableView.reloadData(forRowIndexes: indexes, columnIndexes: IndexSet(integer: 0))
        }
    }

    /// コメントの行の高さ（表の幅で本文を測る）
    func commentHeight(_ id: Int) -> CGFloat {
        if let height = commentHeights[id] { return height }
        let item = commentItem(id)
        let height = DiffCommentCellView.height(
            body: item?.body ?? "", editing: commentDrafts[id] != nil, width: tableView.bounds.width
        )
        commentHeights[id] = height
        return height
    }

    /// 表の幅が変わった。コメントの行の高さを測り直す
    func tableWidthDidChange() {
        let width = tableView.bounds.width
        guard width != commentLayoutWidth else { return }
        commentLayoutWidth = width
        commentHeights = [:]
        let indexes = IndexSet(rows.rows.indices.filter { if case .comment = rows.rows[$0] { true } else { false } })
        if !indexes.isEmpty {
            tableView.noteHeightOfRows(withIndexesChanged: indexes)
        }
    }

    /// コメントの行のセル
    func commentCell(for id: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: DiffCommentCellView.reuseIdentifier, owner: self) as? DiffCommentCellView
            ?? DiffCommentCellView(frame: .zero)
        guard let item = commentItem(id) else {
            cell.configure(title: "", body: "", editingText: nil)
            return cell
        }
        cell.configure(
            title: DiffCommentPresentation.title(side: item.side, lines: item.lines),
            body: item.body,
            editingText: commentDrafts[id]
        )
        cell.editHandler = { [weak self] in self?.editComment(id) }
        cell.deleteHandler = { [weak self] in self?.deleteComment(id) }
        cell.cancelHandler = { [weak self] in self?.cancelComment(id) }
        cell.saveHandler = { [weak self] in self?.saveComment(id) }
        cell.textChangeHandler = { [weak self] text in
            guard let self, self.commentDrafts[id] != nil else { return }
            self.commentDrafts[id] = text
            self.commentDelegate?.diffViewDidEditComment(self)
        }
        return cell
    }

    /// 見えていれば、そのコメントの行のセル
    func commentCellView(_ id: Int) -> DiffCommentCellView? {
        guard isViewLoaded, let row = commentRow(id) else { return nil }
        return tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? DiffCommentCellView
    }

    // MARK: - 付ける

    /// 選んだ行（行の選択がなければ文字の選択にかかる行）にコメントを付けられるか。書いている途中なら付けられる（その行へ戻る）
    var canBeginComment: Bool {
        canBeginComment(rows: referencedDiffRows, column: lastClickedColumn)
    }

    func canBeginComment(rows selected: [DiffRow], column: DiffColumn?) -> Bool {
        guard commentsEnabled, commentDelegate != nil else { return false }
        return commentComposer != nil || DiffCommentPresentation.target(of: selected, layout: layout, column: column) != nil
    }

    /// エージェント > コメントを追加…。選んだ行の後に、書いている状態の行を出してフォーカスを移す。
    /// 書いている途中なら、今の入力を捨てずにその行へフォーカスを戻す。付けられなければ false
    @discardableResult
    func beginComment() -> Bool {
        beginComment(rows: referencedDiffRows, column: lastClickedColumn)
    }

    @discardableResult
    func beginComment(rows selected: [DiffRow], column: DiffColumn?) -> Bool {
        guard canBeginComment(rows: selected, column: column) else { return false }
        if commentComposer == nil, let target = DiffCommentPresentation.target(of: selected, layout: layout, column: column) {
            let id = DiffCommentItem.composerID
            commentComposer = DiffCommentItem(id: id, side: target.side, lines: target.lines, body: "")
            commentDrafts[id] = ""
            reloadComments(changed: [id])
        }
        focusComment(DiffCommentItem.composerID)
        return true
    }

    /// コンテキストメニューの「コメントを追加…」
    @objc func addCommentFromMenu(_ sender: Any?) {
        guard beginComment(rows: contextCommentRows(clickedRow: tableView.clickedRow), column: contextMenuColumn) else {
            NSSound.beep()
            return
        }
    }

    /// コンテキストメニューの対象の行。右クリックした行が行の選択か文字の選択の中ならその選択、外ならその行
    func contextCommentRows(clickedRow row: Int) -> [DiffRow] {
        guard row >= 0, rows.rows.indices.contains(row) else { return referencedDiffRows }
        if tableView.selectedRowIndexes.contains(row) { return selectedDiffRows }
        if let selection = renderContext.textSelection, let range = AgentSelectionLines.tableRows(of: selection), range.contains(row) {
            return referencedDiffRows
        }
        return [rows.rows[row]]
    }

    func addCommentMenuItem(to menu: NSMenu) {
        guard commentsEnabled else { return }
        if !menu.items.isEmpty {
            menu.addItem(.separator())
        }
        let item = NSMenuItem(title: DiffCommentPresentation.addCommentTitle, action: #selector(addCommentFromMenu(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    // MARK: - 直す、消す

    /// 「編集」。書いている状態にする
    func editComment(_ id: Int) {
        guard let item = commentItem(id), id != DiffCommentItem.composerID else { return }
        if commentDrafts[id] == nil {
            commentDrafts[id] = item.body
            reloadComments(changed: [id])
        }
        focusComment(id)
    }

    /// 「コメント」（⌘Return）。新しいコメントは下書きに足し、直したコメントは本文を置き換える。
    /// 新しいコメントの本文が空白だけなら足さない。直して空白だけにしたら元に戻す
    func saveComment(_ id: Int) {
        guard let item = commentItem(id), let text = commentDrafts[id] else { return }
        let isBlank = DiffCommentPresentation.isBlank(text)
        if id == DiffCommentItem.composerID {
            guard !isBlank, let delegate = commentDelegate,
                  delegate.diffView(self, addCommentOn: item.side, lines: item.lines, body: text)
            else {
                NSSound.beep()
                return
            }
            commentComposer = nil
        } else if !isBlank {
            guard let delegate = commentDelegate, delegate.diffView(self, updateComment: id, body: text) else {
                NSSound.beep()
                return
            }
        }
        commentDrafts[id] = nil
        reloadComments(changed: [id])
        view.window?.makeFirstResponder(tableView)
    }

    /// 「キャンセル」（⎋）。新しいコメントは捨て、直していたコメントは元に戻す
    func cancelComment(_ id: Int) {
        guard commentDrafts[id] != nil else { return }
        commentDrafts[id] = nil
        if id == DiffCommentItem.composerID {
            commentComposer = nil
        }
        reloadComments(changed: [id])
        view.window?.makeFirstResponder(tableView)
    }

    /// 「削除…」。受け手が確かめてから消す
    func deleteComment(_ id: Int) {
        guard id != DiffCommentItem.composerID, commentItem(id) != nil else { return }
        commentDelegate?.diffView(self, deleteComment: id)
    }

    // MARK: - 見せる

    /// コメントの行を見える位置へスクロールし、書いている状態なら入力欄にフォーカスを移す
    func focusComment(_ id: Int) {
        revealComment(id)
        guard commentDrafts[id] != nil, isViewLoaded, let row = commentRow(id),
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? DiffCommentCellView
        else { return }
        view.window?.makeFirstResponder(cell.textView)
    }

    /// コメントの行を見える位置へスクロールする。まだ配置していなければ、配置した後に見せる
    func revealComment(_ id: Int) {
        if let item = commentItem(id) {
            for case .collapsed(let gap) in rows.rows {
                let range = item.side == .old ? gap.old : gap.new
                if range.contains(item.lines.upperBound) {
                    expand(gap, .all)
                    break
                }
            }
        }
        guard let row = commentRow(id) else { return }
        if isViewLoaded, scrollView.contentView.bounds.height > 0 {
            scrollToReveal(row..<(row + 1))
        } else {
            pendingRevealRows = row..<(row + 1)
        }
    }
}
