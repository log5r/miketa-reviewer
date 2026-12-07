import AppKit
import WorkspaceKit

// レビューコメント（T71。設計書 2.5 の「レビューコメント」。仕様 RV-02、DF-16。計画 3 の M13）

extension WorkspaceWindowController {
    /// エージェント > コメントを追加…（⌃⌘C）。選択中の差分のタブなら選んだ行に（T71）、エディタなら選択の行に（T72）コメントを付け始める
    @objc func addReviewComment(_ sender: Any?) {
        guard canAddReviewComment else {
            NSSound.beep()
            return
        }
        if let diffView = editorTabs.selectedDiffTabViewController?.visibleDiffViewController {
            diffView.beginComment()
        } else {
            editorTabs.selectedDocumentViewController?.beginComment()
        }
    }

    /// 選択中のタブで、選んだ行にコメントを付けられるか（差分で書いている途中なら、その行へ戻れる）
    var canAddReviewComment: Bool {
        guard let window, window.attachedSheet == nil else { return false }
        if let diffTab = editorTabs.selectedDiffTabViewController {
            return diffTab.visibleDiffViewController?.canBeginComment ?? false
        }
        return editorTabs.selectedDocumentViewController?.canBeginComment ?? false
    }

    /// 下書きのコメントの差分を開き（同じ比較のタブがあればそれを選び、なければプレビューで開く）、コメントの行を見せる
    func openReviewComment(_ id: ReviewCommentID) {
        guard let window, let comment = session.reviewComments.comment(id) else { return }
        let documents = session.documents
        // エディタのコメントは、ファイルをプレビューで開いて最初の行に挿入位置を置き、ポップオーバーを出す（T72）
        if case .editor(let path) = comment.source {
            session.requestOpen(FileOpenRequest(path: path, presentation: .preview, line: comment.lines.lowerBound + 1))
            editorTabs.applyModelChanges()
            guard let document = documents.document(at: path), let controller = editorTabs.documentViewController(for: document) else {
                NSSound.beep()
                return
            }
            controller.revealComment(id)
            return
        }
        let document: OpenDocument?
        var target = comment.source
        if case .diff(let location, .workingTreeToIndex) = target,
           case .list(let changes, _) = ChangesNavigatorViewController.content(of: session.repository) {
            let groups = changes.groups.filter { $0.items.contains { $0.diffLocation == location } }
            if groups.map(\.group) == [.staged] { target = .diff(location, .indexToHead) }
        }
        if let existing = documents.documents.first(where: { ReviewCommentSource.of($0) == target }) {
            documents.select(existing)
            document = existing
        } else {
            switch target {
            case .diff(let location, let comparison):
                document = documents.openDiff(location, comparison: comparison, presentation: .preview)
            case .turnChange(let target, let location):
                document = documents.openTurnChange(target, location: location, presentation: .preview)
            case .diskComparison(let path):
                // ディスクとの比較は、そのファイルのエディタのタブから開く（エディタのタブを閉じていれば開けない）
                document = documents.document(at: path).flatMap { documents.openDiskComparison(for: $0) }
            case .editor:
                document = nil
            }
        }
        guard let document else {
            ReviewCommentAlert.showSavedExcerpt(comment, on: window)
            return
        }
        editorTabs.applyModelChanges()
        editorTabs.diffTabViewController(for: document)?.revealComment(id) { [weak window] comment in
            if let window { ReviewCommentAlert.showSavedExcerpt(comment, on: window) }
        }
    }
}
