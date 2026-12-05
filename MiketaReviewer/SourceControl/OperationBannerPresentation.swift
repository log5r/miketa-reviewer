import AppKit
import GitKit
import WorkspaceKit

/// 進行中の操作のバナーの中身（T49。設計書 2.3 の「進行中の操作のバナー」。仕様 GIT-09、NFR-09）。
///
/// 状態から作る値で、バナーはこれが変わったときだけ作り直す
nonisolated struct OperationBannerContent: Equatable {
    /// バナーのボタン（並べる順）
    enum Command: Equatable, CaseIterable {
        /// 続行。マージでは「マージをコミット…」（コミットの入力欄へ移る。計画 2 の K12）
        case `continue`
        /// スキップ（リベース、チェリーピック、revert）
        case skip
        /// 中止…（確認を出す）
        case abort

        /// 「ソース管理」のメニューの項目と同じセレクタ
        var action: Selector {
            switch self {
            case .continue: #selector(WorkspaceWindowController.continueInProgressOperation(_:))
            case .skip: #selector(WorkspaceWindowController.skipInProgressOperation(_:))
            case .abort: #selector(WorkspaceWindowController.abortInProgressOperation(_:))
            }
        }

        /// UI テストで探すための識別子（NFR-09）
        var accessibilityIdentifier: String {
            switch self {
            case .continue: "operation-banner-continue"
            case .skip: "operation-banner-skip"
            case .abort: "operation-banner-abort"
            }
        }
    }

    struct Button: Equatable {
        var command: Command
        var title: String
        var isEnabled: Bool
        /// ヘルプタグ。できなければ理由
        var help: String
    }

    var operation: InProgressOperation
    var message: String
    /// 競合が残っていれば注意、なければ知らせ
    var hasConflicts: Bool
    var buttons: [Button]

    /// 状態から作る。進行中の操作がなければ nil。
    /// - Parameters:
    ///   - blocker: 続行・中止・スキップの可否（`RemoteOperations.blocker(for:)`）
    ///   - canCommit: マージの続行で、コミットの入力欄へ移れるか（信頼済みで読み込み済み。ほかの操作の最中でない）
    static func make(
        status: InProgressOperationStatus?,
        blocker: (OperationAction) -> OperationControlBlocker?,
        canCommit: Bool
    ) -> OperationBannerContent? {
        guard let status else { return nil }
        let operation = status.operation
        var buttons: [Button] = []
        for command in Command.allCases {
            switch (command, operation) {
            case (.continue, .merge):
                // マージの続行はコミットで行う（K12）。競合が残っていればコミットできない
                let reason: OperationControlBlocker? = status.conflictCount > 0 ? .unresolvedConflicts : (canCommit ? nil : .busy)
                buttons.append(Button(
                    command: command, title: OperationBannerPresentation.commitMerge,
                    isEnabled: reason == nil, help: reason.map(OperationBannerPresentation.reason) ?? OperationBannerPresentation.commitMergeHelp
                ))
            case (.skip, .merge):
                continue
            default:
                let action = command.operationAction
                let reason = blocker(action)
                buttons.append(Button(
                    command: command, title: OperationBannerPresentation.buttonTitle(command),
                    isEnabled: reason == nil,
                    help: reason.map(OperationBannerPresentation.reason) ?? OperationBannerPresentation.help(command, operation: operation)
                ))
            }
        }
        return OperationBannerContent(
            operation: operation,
            message: OperationBannerPresentation.message(for: status),
            hasConflicts: status.conflictCount > 0,
            buttons: buttons
        )
    }
}

extension OperationBannerContent.Command {
    /// git への指示
    nonisolated var operationAction: OperationAction {
        switch self {
        case .continue: .continue
        case .skip: .skip
        case .abort: .abort
        }
    }
}

/// 進行中の操作の文言（T49。仕様 GIT-09）
nonisolated enum OperationBannerPresentation {
    // MARK: - バナー

    /// バナーの本文。操作の種類と、競合の数か次にすること
    static func message(for status: InProgressOperationStatus) -> String {
        let title = inProgressTitle(status.operation)
        let detail: String
        if status.conflictCount > 0 {
            detail = String(
                localized: "Unresolved conflicts: \(status.conflictCount). Resolve them and stage the files to continue.",
                comment: "Second sentence of the banner for a merge, rebase, cherry-pick, or revert in progress. The argument is the number of conflicted files"
            )
        } else if status.operation == .merge {
            detail = String(
                localized: "No conflicts remain. Commit the merge to finish it.",
                comment: "Second sentence of the banner for a merge in progress without conflicts"
            )
        } else {
            detail = String(
                localized: "No conflicts remain. Continue to apply the remaining commits.",
                comment: "Second sentence of the banner for a rebase, cherry-pick, or revert in progress without conflicts"
            )
        }
        // 文のつなぎ方が言語で違う（日本語は空白を入れない）ので、ほかの「%@ %@」と分けた鍵にする
        return String(
            localized: "operation-banner.message",
            defaultValue: "\(title) \(detail)",
            comment: "Banner for an operation in progress. The arguments are the operation sentence and the conflict sentence"
        )
    }

    /// 「マージの途中です。」など
    static func inProgressTitle(_ operation: InProgressOperation) -> String {
        switch operation {
        case .merge: String(localized: "A merge is in progress.", comment: "First sentence of the banner while Git is merging")
        case .rebase: String(localized: "A rebase is in progress.", comment: "First sentence of the banner while Git is rebasing")
        case .cherryPick: String(localized: "A cherry-pick is in progress.", comment: "First sentence of the banner while Git is cherry-picking")
        case .revert: String(localized: "A revert is in progress.", comment: "First sentence of the banner while Git is reverting")
        }
    }

    /// マージの続行のボタン（コミットの入力欄へ移る）
    static var commitMerge: String {
        String(localized: "Commit Merge…", comment: "Banner button and Source Control menu item that moves to the commit message to finish a merge")
    }

    static var commitMergeHelp: String {
        String(localized: "Write the commit message to finish the merge", comment: "Help tag of the Commit Merge button in the banner")
    }

    /// バナーのボタンの文字
    static func buttonTitle(_ command: OperationBannerContent.Command) -> String {
        switch command {
        case .continue: String(localized: "Continue", comment: "Banner button that continues a rebase, cherry-pick, or revert")
        case .skip: String(localized: "Skip", comment: "Banner button that skips the commit being applied by a rebase, cherry-pick, or revert")
        case .abort: String(localized: "Abort…", comment: "Banner button that aborts a merge, rebase, cherry-pick, or revert after confirmation")
        }
    }

    /// できるときのヘルプタグ
    static func help(_ command: OperationBannerContent.Command, operation: InProgressOperation) -> String {
        switch command {
        case .continue:
            String(localized: "Commit the resolved changes and apply the remaining commits", comment: "Help tag of the Continue button in the banner")
        case .skip:
            String(localized: "Leave out the commit being applied and go on to the next one", comment: "Help tag of the Skip button in the banner")
        case .abort:
            abortHelp(operation)
        }
    }

    private static func abortHelp(_ operation: InProgressOperation) -> String {
        switch operation {
        case .merge: String(localized: "Stop the merge and go back to the state before it started", comment: "Help tag of the Abort button in the banner while merging")
        case .rebase: String(localized: "Stop the rebase and go back to the state before it started", comment: "Help tag of the Abort button in the banner while rebasing")
        case .cherryPick: String(localized: "Stop the cherry-pick and go back to the state before it started", comment: "Help tag of the Abort button in the banner while cherry-picking")
        case .revert: String(localized: "Stop the revert and go back to the state before it started", comment: "Help tag of the Abort button in the banner while reverting")
        }
    }

    /// できない理由
    static func reason(_ blocker: OperationControlBlocker) -> String {
        switch blocker {
        case .unavailable:
            String(localized: "No Git operation is in progress.", comment: "Help tag of Continue, Skip, or Abort when no merge, rebase, cherry-pick, or revert is in progress")
        case .busy:
            SourceControlPresentation.reason(.busy)
        case .unresolvedConflicts:
            String(localized: "Resolve the conflicts and stage the files first.", comment: "Help tag of Continue or Commit Merge while conflicts remain")
        }
    }

    // MARK: - 「ソース管理」のメニュー

    /// メニューの項目の名前。進行中の操作がなければ一般の名前
    static func menuTitle(_ command: OperationBannerContent.Command, operation: InProgressOperation?) -> String {
        switch (command, operation) {
        case (.continue, .merge?):
            commitMerge
        case (.continue, .rebase?):
            String(localized: "Continue Rebase", comment: "Source Control menu item while rebasing")
        case (.continue, .cherryPick?):
            String(localized: "Continue Cherry-Pick", comment: "Source Control menu item while cherry-picking")
        case (.continue, .revert?):
            String(localized: "Continue Revert", comment: "Source Control menu item while reverting")
        case (.continue, nil):
            String(localized: "Continue Operation", comment: "Disabled Source Control menu item when no merge, rebase, cherry-pick, or revert is in progress")
        case (.skip, _):
            String(localized: "Skip Current Commit", comment: "Source Control menu item that skips the commit being applied by a rebase, cherry-pick, or revert")
        case (.abort, .merge?):
            String(localized: "Abort Merge…", comment: "Source Control menu item while merging")
        case (.abort, .rebase?):
            String(localized: "Abort Rebase…", comment: "Source Control menu item while rebasing")
        case (.abort, .cherryPick?):
            String(localized: "Abort Cherry-Pick…", comment: "Source Control menu item while cherry-picking")
        case (.abort, .revert?):
            String(localized: "Abort Revert…", comment: "Source Control menu item while reverting")
        case (.abort, nil):
            String(localized: "Abort Operation…", comment: "Disabled Source Control menu item when no merge, rebase, cherry-pick, or revert is in progress")
        }
    }

    // MARK: - 中止の確認

    /// 確認の題（「リベースを中止しますか？」）
    static func abortConfirmationTitle(_ operation: InProgressOperation) -> String {
        switch operation {
        case .merge: String(localized: "Abort the merge?", comment: "Title of the alert that confirms aborting a merge")
        case .rebase: String(localized: "Abort the rebase?", comment: "Title of the alert that confirms aborting a rebase")
        case .cherryPick: String(localized: "Abort the cherry-pick?", comment: "Title of the alert that confirms aborting a cherry-pick")
        case .revert: String(localized: "Abort the revert?", comment: "Title of the alert that confirms aborting a revert")
        }
    }

    /// 確認の説明。途中の変更が失われ、スナップショットを記録しないこと（計画 2 の 8.4 の H2）
    static var abortConfirmationText: String {
        String(
            localized: "Git returns the branch and the files to the state before the operation started. Changes made during the operation, such as resolved conflicts, are lost and can’t be restored.",
            comment: "Explanation in the alert that confirms aborting a merge, rebase, cherry-pick, or revert"
        )
    }

    /// 確認の破壊的な操作のボタン（「中止」）
    static var abortButton: String {
        String(localized: "Abort", comment: "Destructive button in the alert that confirms aborting a merge, rebase, cherry-pick, or revert")
    }

    // MARK: - 失敗

    /// 失敗の題
    static func failureTitle(_ action: OperationAction, operation: InProgressOperation) -> String {
        switch (action, operation) {
        case (.abort, .merge): String(localized: "The merge couldn’t be aborted.", comment: "Alert title when git merge --abort failed")
        case (.abort, .rebase): String(localized: "The rebase couldn’t be aborted.", comment: "Alert title when git rebase --abort failed")
        case (.abort, .cherryPick): String(localized: "The cherry-pick couldn’t be aborted.", comment: "Alert title when git cherry-pick --abort failed")
        case (.abort, .revert): String(localized: "The revert couldn’t be aborted.", comment: "Alert title when git revert --abort failed")
        case (.skip, _): String(localized: "The commit couldn’t be skipped.", comment: "Alert title when skipping a commit in a rebase, cherry-pick, or revert failed")
        case (.continue, .rebase): String(localized: "The rebase couldn’t be continued.", comment: "Alert title when git rebase --continue failed")
        case (.continue, .cherryPick): String(localized: "The cherry-pick couldn’t be continued.", comment: "Alert title when git cherry-pick --continue failed")
        case (.continue, .revert): String(localized: "The revert couldn’t be continued.", comment: "Alert title when git revert --continue failed")
        // マージの続行はコミットで行い、ここへは来ない（K12）
        case (.continue, .merge): String(localized: "The commit couldn’t be created.", comment: "Alert title when git commit failed, for example because a hook failed")
        }
    }
}
