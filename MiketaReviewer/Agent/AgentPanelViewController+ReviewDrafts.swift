import AgentKit
import AppKit
import WorkspaceKit

// コメントの下書きのボタンと一覧（T71。設計書 2.3 の「コメントの下書き」。仕様 RV-02。計画 3 の M13）

extension AgentPanelViewController {
    /// 下書きの数をボタンに写す
    func observeReviewDrafts() {
        guard let reviewComments else { return }
        updateReviewDraftsButton()
        reviewDraftsObservation = Task { [weak self] in
            for await _ in Observations({ reviewComments.drafts.count }) {
                guard let self else { return }
                self.updateReviewDraftsButton()
            }
        }
    }

    /// 下書きがあるときだけボタンを出し、件数を題にする。なくなったら一覧を閉じる（購読から。テストからも呼ぶ）
    func updateReviewDraftsButton() {
        let count = reviewComments?.drafts.count ?? 0
        let shows = count > 0
        reviewDraftsButton.title = ReviewDraftsPresentation.buttonTitle(count: count)
        reviewDraftsButton.isHidden = !shows
        inputTopWithoutDrafts?.isActive = !shows
        inputTopWithDrafts?.isActive = shows
        if !shows {
            reviewDraftsPopover?.close()
        }
    }

    /// 「コメントの下書き（n 件）」。一覧をポップオーバーで出す
    @objc func showReviewDrafts(_ sender: Any?) {
        guard let reviewComments, !reviewComments.drafts.isEmpty else { return }
        if let popover = reviewDraftsPopover, popover.isShown {
            popover.close()
            return
        }
        let list = ReviewDraftsViewController(reviewComments: reviewComments, workspacePrefix: workspacePrefix())
        list.onOpen = { [weak self] id in
            self?.reviewDraftsPopover?.close()
            self?.onOpenReviewComment?(id)
        }
        list.onDelete = { [weak self] id in
            self?.deleteReviewDraft(id)
        }
        list.onSend = { [weak self] target in
            self?.sendReviewDrafts(to: target)
        }
        list.hasCurrentSession = model.area?.session != nil
        list.sendableTargets = sendableReviewTargets
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = list
        popover.delegate = self
        reviewDraftsPopover = popover
        reviewDraftsList = list
        popover.show(relativeTo: reviewDraftsButton.bounds, of: reviewDraftsButton, preferredEdge: .maxY)
    }

    /// 送れる送信先。ターンの間は送れず（AG-04）、新しいセッションは始められるときだけ
    var sendableReviewTargets: Set<ReviewSendTarget> {
        let state = model.state
        guard model.area != nil, state.canSend else { return [] }
        if model.area?.session == nil { return state.canStartSession ? [.newSession] : [] }
        return state.canStartSession ? [.currentSession, .newSession] : [.currentSession]
    }

    /// 状態が変わった。開いている一覧の送れる送信先を直す
    func updateReviewSending() {
        reviewDraftsList?.hasCurrentSession = model.area?.session != nil
        reviewDraftsList?.sendableTargets = sendableReviewTargets
    }

    /// 「すべて送信」。すべての下書きを 1 つの発言にして送り、送れたら送った下書きを消す（送っている間に足した下書きは残す）。
    /// 送れなければ下書きを残す（失敗はパネルの知らせに出る）
    func sendReviewDrafts(to target: ReviewSendTarget) {
        guard let reviewComments, !reviewComments.drafts.isEmpty, sendableReviewTargets.contains(target) else {
            NSSound.beep()
            return
        }
        let drafts = reviewComments.drafts
        let text = ReviewPrompt.text(for: drafts, workspacePrefix: workspacePrefix(), labels: ReviewDraftsPresentation.promptLabels)
        reviewDraftsPopover?.close()
        let model = model
        reviewSendTask = Task {
            if await model.send([.text(text)], inNewSession: target == .newSession) {
                reviewComments.remove(Set(drafts.map(\.id)))
            }
        }
    }

    /// 一覧の「削除…」。確かめてから消す
    func deleteReviewDraft(_ id: ReviewCommentID) {
        guard let reviewComments else { return }
        reviewDraftsPopover?.close()
        guard let window = view.window else {
            NSSound.beep()
            return
        }
        let prompter = reviewCommentPrompter
        Task {
            guard await prompter.confirmDeleteComment(on: window) else { return }
            reviewComments.remove(id)
        }
    }
}

extension AgentPanelViewController: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        if (notification.object as? NSPopover) === reviewDraftsPopover {
            reviewDraftsPopover = nil
            reviewDraftsList = nil
        }
    }
}
