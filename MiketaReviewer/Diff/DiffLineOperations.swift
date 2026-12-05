import AppKit
import DiffCore
import GitKit
import WorkspaceKit

/// 差分のタブの選んだ変更の操作を受け持つ（T46。設計書 8.2 の「ステージ、アンステージ、破棄」）。テストで差し替える
@MainActor
protocol DiffLineOperating: AnyObject {
    /// 選んだ変更をステージ・アンステージ・破棄する。破棄なら記録したスナップショットを返す
    func apply(
        _ operation: DiffLineOperation, to diff: FileDiff, basis: DiffEditBasis,
        selection: IndexEdit.Selection, order: IndexEdit.LineOrder
    ) async throws -> Snapshot?
}

extension RepositoryModel: DiffLineOperating {}

/// 差分ビューのハンクのボタンとコンテキストメニューの受け手（差分のタブ）
@MainActor
protocol DiffLineOperationDelegate: AnyObject {
    /// 今その操作を始められるか（ほかの操作が動いていない、前提がある）
    func diffView(_ controller: DiffViewController, canPerform operation: DiffLineOperation) -> Bool
    /// 選んだ変更に操作をする
    func diffView(_ controller: DiffViewController, perform operation: DiffLineOperation, selection: IndexEdit.Selection)
}

/// ハンク見出しのボタンの題の種類（T73）
enum DiffLineOperationStyle: Sendable {
    /// Git の操作の題（「ハンクをステージ」など）
    case git
    /// レビューの採否の題（ターンの差分。「ハンクを採用」「ハンクを差し戻す…」）
    case review
}

/// 選んだ変更の操作の文言（T46。純粋な関数。テストする）
enum DiffLineOperationPresentation {
    /// ハンク見出しのボタンの題（読み上げのラベルにも使う）。ターンの差分（T73）では採否の題にする
    static func hunkButtonTitle(_ operation: DiffLineOperation, style: DiffLineOperationStyle = .git) -> String {
        if style == .review {
            switch operation {
            case .stage:
                return String(localized: "Accept Hunk", comment: "Button on a hunk header in the diff of an agent turn that accepts the hunk by staging it")
            case .discard:
                return String(localized: "Revert Hunk…", comment: "Button on a hunk header in the diff of an agent turn that reverts the hunk after confirmation")
            case .unstage:
                break
            }
        }
        return switch operation {
        case .stage:
            String(localized: "Stage Hunk", comment: "Button on a hunk header in a diff that stages the hunk")
        case .unstage:
            String(localized: "Unstage Hunk", comment: "Button on a hunk header in a diff that unstages the hunk")
        case .discard:
            String(localized: "Discard Hunk…", comment: "Button on a hunk header in a diff that discards the hunk after confirmation")
        }
    }

    /// ハンク見出しのボタンのヘルプタグ。ステージと破棄には採否の意味（RV-03。T73）を添える
    static func hunkButtonHelp(_ operation: DiffLineOperation, style: DiffLineOperationStyle = .git) -> String {
        switch (operation, style) {
        case (.stage, .git):
            String(localized: "Stage this hunk to accept it.", comment: "Help tag of the Stage Hunk button in a diff")
        case (.discard, .git):
            String(localized: "Discard this hunk to revert it.", comment: "Help tag of the Discard Hunk button in a diff")
        case (.stage, .review):
            String(localized: "Accept this hunk by staging it.", comment: "Help tag of the Accept Hunk button in the diff of an agent turn")
        case (.discard, .review):
            String(localized: "Revert this hunk to its content at the start of the turn.", comment: "Help tag of the Revert Hunk button in the diff of an agent turn")
        case (.unstage, _):
            hunkButtonTitle(.unstage)
        }
    }

    /// 差し戻しの確認（T73）。ターンの差分の選んだ変更を、ターンの開始時の内容に戻す
    static func revertConfirmation(fileName: String, hasUnsavedChanges: Bool) -> ChangesPresentation.DiscardConfirmation {
        var paragraphs = [String(
            localized: "The selected changes go back to their content at the start of the turn. MiketaReviewer records a snapshot of the files before reverting.",
            comment: "Explanation in the alert shown before reverting the selected changes in the diff of an agent turn"
        )]
        if hasUnsavedChanges {
            paragraphs.append(String(
                localized: "“\(fileName)” has unsaved changes in the editor. After discarding, they’ll differ from the file on disk.",
                comment: "Note in the alert shown before discarding the selected changes in a diff when the file has unsaved changes. The argument is the file name"
            ))
        }
        return ChangesPresentation.DiscardConfirmation(
            message: String(
                localized: "Revert the selected changes in “\(fileName)”?",
                comment: "Title of the alert shown before reverting the selected changes in the diff of an agent turn. The argument is the file name"
            ),
            informativeText: paragraphs.joined(separator: "\n\n")
        )
    }

    /// コンテキストメニューの題（「ソース管理」のメニューと同じ）
    static func menuTitle(_ operation: DiffLineOperation) -> String {
        switch operation {
        case .stage: SourceControlStrings.stage
        case .unstage: SourceControlStrings.unstage
        case .discard: SourceControlStrings.discard
        }
    }

    /// 破棄の確認（K7、K8）。`hasUnsavedChanges` は、同じファイルのエディタのタブに未保存の変更があるか
    static func discardConfirmation(fileName: String, hasUnsavedChanges: Bool) -> ChangesPresentation.DiscardConfirmation {
        var paragraphs = [String(
            localized: "The selected unstaged changes go back to the staged content, or to the last commit if nothing is staged. MiketaReviewer records a snapshot of the files before discarding.",
            comment: "Explanation in the alert shown before discarding the selected changes in a diff"
        )]
        if hasUnsavedChanges {
            paragraphs.append(String(
                localized: "“\(fileName)” has unsaved changes in the editor. After discarding, they’ll differ from the file on disk.",
                comment: "Note in the alert shown before discarding the selected changes in a diff when the file has unsaved changes. The argument is the file name"
            ))
        }
        return ChangesPresentation.DiscardConfirmation(
            message: String(
                localized: "Discard the selected changes in “\(fileName)”?",
                comment: "Title of the alert shown before discarding the selected changes in a diff. The argument is the file name"
            ),
            informativeText: paragraphs.joined(separator: "\n\n")
        )
    }

    /// 計算した後にインデックスか作業ツリーが変わって、操作をしなかったときの知らせ
    static var staleDiffNotice: ChangesPresentation.DiscardConfirmation {
        ChangesPresentation.DiscardConfirmation(
            message: String(localized: "The diff has changed.", comment: "Title of the alert shown when staging or discarding selected changes was stopped because the file or the index changed"),
            informativeText: String(
                localized: "The file or its staged content changed after the diff was shown, so nothing was changed. The diff has been updated. Select the changes again.",
                comment: "Explanation in the alert shown when staging or discarding selected changes was stopped because the file or the index changed"
            )
        )
    }

    /// 計算した後に変わったことを表すエラーか（知らせて計算し直す）
    static func isStaleDiffError(_ error: any Error) -> Bool {
        switch error {
        case GitIndexError.indexChanged, RepositoryError.workingTreeChanged: true
        default: false
        }
    }
}
