import AppKit
import DiffCore
import WorkspaceKit

/// エディタのレビューコメント（T72。設計書 2.5 の「エディタのコメント」。仕様 RV-02、DF-16。計画 3 の M13）。
///
/// ガターの左端に、このファイルのコメントの範囲の最後の行の印を出し、印のクリックとメニューの「コメントを追加…」で
/// ポップオーバー（`EditorCommentPopoverController`）を出す。下書きはウィンドウの `ReviewComments` に持つ
extension DocumentViewController {
    /// このファイルのコメントの比較
    var commentSource: ReviewCommentSource {
        .editor(document.path)
    }

    /// このファイルのコメント（作った順）
    var editorComments: [ReviewComment] {
        reviewComments?.drafts(for: commentSource) ?? []
    }

    // MARK: - 印

    /// 下書きの変化を印とポップオーバーに写す
    func observeReviewComments() {
        guard let reviewComments else { return }
        let document = document
        commentsObservationTask = Task { [weak self] in
            for await _ in Observations({ () -> Int in
                _ = reviewComments.drafts
                _ = document.path
                return 0
            }) {
                guard let self else { return }
                self.updateReviewComments()
            }
        }
    }

    /// エディタを作ったとき。印のクリックを受ける
    func startReviewComments(in editor: CodeEditorView) {
        editor.gutter.onCommentClick = { [weak self] line, _ in
            self?.showCommentPopover(forLine: line)
        }
        updateReviewComments()
    }

    /// 印の行と、出しているポップオーバーの中身を下書きに合わせる（購読から。テストからも呼ぶ）
    func updateReviewComments() {
        let comments = editorComments
        editor?.gutter.commentLines = Set(comments.map(\.lines.upperBound))
        guard let controller = commentPopoverController, let line = commentPopoverLine else { return }
        var items = Self.items(of: comments.filter { $0.lines.upperBound == line })
        if let composer = controller.items.first(where: { $0.id == DiffCommentItem.composerID }) {
            items.append(composer)
        }
        if items.isEmpty {
            closeCommentPopover()
        } else {
            controller.setItems(items)
        }
    }

    static func items(of comments: [ReviewComment]) -> [DiffCommentItem] {
        comments.map { DiffCommentItem(id: $0.id.rawValue, side: $0.side, lines: $0.lines, body: $0.body) }
    }

    // MARK: - 付ける

    /// 選択の行（選択がなければ挿入位置の行。0 始まり）
    var commentTargetLines: ClosedRange<Int>? {
        guard let textView = editor?.textView, let lineIndex = attachedDocument?.lineIndex else { return nil }
        if let lines = AgentSelectionLines.lines(of: textView.selectedRange(), in: lineIndex) {
            return (lines.lowerBound - 1)...(lines.upperBound - 1)
        }
        return textView.insertionPointLine.map { $0...$0 }
    }

    /// エディタを出していて、コメントを付けられるか
    var canBeginComment: Bool {
        reviewComments != nil && editor?.superview != nil && attachedDocument != nil && commentTargetLines != nil
    }

    /// エージェント > コメントを追加…（ウィンドウから）。選択の行に、書いている状態のポップオーバーを出す。付けられなければ false
    @discardableResult
    func beginComment() -> Bool {
        guard canBeginComment, let lines = commentTargetLines else { return false }
        let composer = DiffCommentItem(id: DiffCommentItem.composerID, side: .new, lines: lines, body: "")
        let existing = Self.items(of: editorComments.filter { $0.lines.upperBound == lines.upperBound })
        showCommentPopover(forLine: lines.upperBound, items: existing + [composer], drafts: [DiffCommentItem.composerID: ""])
        return true
    }

    // MARK: - ポップオーバー

    /// 行の印のコメントをポップオーバーで出す
    func showCommentPopover(forLine line: Int) {
        let items = Self.items(of: editorComments.filter { $0.lines.upperBound == line })
        guard !items.isEmpty else { return }
        showCommentPopover(forLine: line, items: items, drafts: [:])
    }

    private func showCommentPopover(forLine line: Int, items: [DiffCommentItem], drafts: [Int: String]) {
        guard let editor, let lineIndex = attachedDocument?.lineIndex, line < lineIndex.lineCount else { return }
        closeCommentPopover()
        editor.textView.scrollRangeToVisible(NSRange(lineIndex.range(ofLine: line)))
        editor.gutter.layoutSubtreeIfNeeded()
        let rect = editor.gutter.commentRect(forLine: line)
            ?? NSRect(x: 0, y: 0, width: LineNumberGutter.commentColumnWidth, height: editor.gutter.bounds.height)
        let controller = EditorCommentPopoverController(items: items, drafts: drafts)
        controller.onSave = { [weak self] item, text in
            self?.saveComment(item, text: text) ?? false
        }
        controller.onDelete = { [weak self] id in
            self?.deleteComment(ReviewCommentID(rawValue: id))
        }
        controller.onClose = { [weak self] in
            self?.closeCommentPopover()
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        commentPopover = popover
        commentPopoverController = controller
        commentPopoverLine = line
        controller.loadViewIfNeeded()
        // 見えていないウィンドウ（ユニットテスト）ではポップオーバーを出さない
        if editor.window?.isVisible == true {
            popover.show(relativeTo: rect, of: editor.gutter, preferredEdge: .maxX)
        }
        controller.focusFirstEditor()
    }

    /// ポップオーバーを閉じ、エディタにフォーカスを戻す
    func closeCommentPopover() {
        guard let popover = commentPopover else { return }
        commentPopover = nil
        commentPopoverController = nil
        commentPopoverLine = nil
        popover.close()
        if let textView = editor?.textView {
            view.window?.makeFirstResponder(textView)
        }
    }

    /// 「コメント」。新しいコメントは下書きに足し（抜粋はそのときのバッファの行）、直したコメントは本文を置き換える
    func saveComment(_ item: DiffCommentItem, text: String) -> Bool {
        guard let reviewComments else { return false }
        if item.id == DiffCommentItem.composerID {
            let excerpt = attachedDocument.map { Self.excerpt(of: item.lines, in: $0) } ?? []
            guard reviewComments.add(source: commentSource, side: .new, lines: item.lines, excerpt: excerpt, body: text) != nil else {
                return false
            }
        } else {
            guard reviewComments.update(ReviewCommentID(rawValue: item.id), body: text) else { return false }
        }
        updateReviewComments()
        return true
    }

    /// バッファの行の本文（改行を含まない）。行の数を超えた行は除く
    static func excerpt(of lines: ClosedRange<Int>, in textDocument: TextDocument) -> [String] {
        let lineIndex = textDocument.lineIndex
        return lines.compactMap { line in
            guard line < lineIndex.lineCount else { return nil }
            return textDocument.buffer.substring(in: lineIndex.range(ofLine: line))
        }
    }

    /// 「削除…」。確かめてから消す
    func deleteComment(_ id: ReviewCommentID) {
        guard let reviewComments, commentDeletionTask == nil, let window = view.window else {
            NSSound.beep()
            return
        }
        let prompter = reviewCommentPrompter
        commentDeletionTask = Task { [weak self] in
            defer { self?.commentDeletionTask = nil }
            guard await prompter.confirmDeleteComment(on: window) else { return }
            reviewComments.remove(id)
            self?.updateReviewComments()
        }
    }

    // MARK: - 開く（下書きの一覧から）

    /// コメントの行を見せてポップオーバーを出す。エディタをまだ出していなければ、出して表示の状態を戻した後に出す
    func revealComment(_ id: ReviewCommentID) {
        pendingCommentReveal = id
        applyPendingCommentRevealIfPossible()
    }

    func applyPendingCommentRevealIfPossible() {
        guard let id = pendingCommentReveal, isViewLoaded else { return }
        if editor?.superview == nil {
            if noticeView?.superview != nil { pendingCommentReveal = nil }
            return
        }
        guard let editor, !needsViewStateRestore, editor.textView.document != nil, editor.contentView.bounds.height > 0 else { return }
        pendingCommentReveal = nil
        guard let comment = reviewComments?.comment(id), comment.source == commentSource else { return }
        showCommentPopover(forLine: comment.lines.upperBound)
    }
}
