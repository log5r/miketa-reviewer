import AppKit
import WorkspaceKit

// レビューコメント（T71。設計書 2.5 の「レビューコメント」。仕様 RV-02、DF-16。計画 3 の M13）

extension WorkspaceWindowController {
    /// エージェント > コメントを追加…（⌃⌘C）。選択中の差分のタブの、選んだ行にコメントを付け始める
    @objc func addReviewComment(_ sender: Any?) {
        guard canAddReviewComment, let diffView = editorTabs.selectedDiffTabViewController?.visibleDiffViewController,
              diffView.beginComment()
        else {
            NSSound.beep()
            return
        }
    }

    /// 選択中の差分のタブで、選んだ行にコメントを付けられるか（書いている途中なら、その行へ戻れる）
    var canAddReviewComment: Bool {
        guard let window, window.attachedSheet == nil else { return false }
        return editorTabs.selectedDiffTabViewController?.visibleDiffViewController?.canBeginComment ?? false
    }

    /// 下書きのコメントの差分を開き（同じ比較のタブがあればそれを選び、なければプレビューで開く）、コメントの行を見せる
    func openReviewComment(_ id: ReviewCommentID) {
        guard let comment = session.reviewComments.comment(id) else { return }
        let documents = session.documents
        let document: OpenDocument?
        if let existing = documents.documents.first(where: { ReviewCommentSource.of($0) == comment.source }) {
            documents.select(existing)
            document = existing
        } else {
            switch comment.source {
            case .diff(let location, let comparison):
                document = documents.openDiff(location, comparison: comparison, presentation: .preview)
            case .turnChange(let target, let location):
                document = documents.openTurnChange(target, location: location, presentation: .preview)
            case .diskComparison(let path):
                // ディスクとの比較は、そのファイルのエディタのタブから開く（エディタのタブを閉じていれば開けない）
                document = documents.document(at: path).flatMap { documents.openDiskComparison(for: $0) }
            }
        }
        guard let document else {
            NSSound.beep()
            return
        }
        editorTabs.applyModelChanges()
        editorTabs.diffTabViewController(for: document)?.revealComment(id)
    }
}
