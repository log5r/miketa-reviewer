import AppKit
import DiffCore
import GitKit
import WorkspaceKit

/// 差分のタブの見せ方（T43。設計書 2.5 の「差分のタブ」。仕様 DF-13、DF-17）。中身から出すものを決める純粋な関数
enum DiffTabPresentation {
    /// 中身の代わりに出す案内
    struct Notice: Equatable {
        var title: String
        var message: String
        /// 案内のボタン（「差分を表示」）。なければ nil
        var actionTitle: String?
    }

    /// タブに出すもの
    enum Display {
        /// 計算中（初めての計算）
        case loading
        /// 差分ビュー
        case diff(DiffViewContent)
        case notice(Notice)
    }

    /// - Parameter kind: タブの種類。ディスクとの比較のタブ（T51）では、読めなかったときの文言を変える
    static func display(of content: DiffDocumentContent, title: String, kind: OpenDocumentKind = .diff) -> Display {
        switch content {
        case .notLoaded, .loading:
            return .loading
        case .failed(let error):
            let message = switch kind {
            case .diskComparison: diskComparisonFailureMessage
            case .proposal: proposalFailureMessage
            case .file, .diff, .turnChange: failureMessage(error)
            }
            return .notice(Notice(title: cannotShowTitle, message: message, actionTitle: nil))
        case .loaded(let content):
            switch content.body {
            case .text(let diff):
                return .diff(DiffViewContent(title: title, diff: diff.diff, oldLines: diff.oldLines, newLines: diff.newLines))
            case .identical:
                return .notice(Notice(
                    title: String(localized: "No Changes", comment: "Title shown in a diff tab when both sides are the same"),
                    message: String(localized: "The contents are the same on both sides.", comment: "Message shown in a diff tab when both sides are the same"),
                    actionTitle: nil
                ))
            case .binary(let oldSize, let newSize):
                return .notice(Notice(
                    title: String(localized: "Binary File", comment: "Title shown in a diff tab for a binary file"),
                    message: String(localized: "A text diff isn’t shown for binary files.", comment: "Message shown in a diff tab for a binary file")
                        + sizeSuffix(old: oldSize, new: newSize),
                    actionTitle: nil
                ))
            case .tooLarge(let oldSize, let newSize):
                return .notice(Notice(
                    title: String(localized: "Large File", comment: "Title shown in a diff tab for a file too large to compare automatically"),
                    message: String(
                        localized: "This file is large, so its diff isn’t computed automatically.",
                        comment: "Message shown in a diff tab for a file too large to compare automatically"
                    ) + sizeSuffix(old: oldSize, new: newSize),
                    actionTitle: showDiffTitle
                ))
            case .submodule(let old, let new, let workingTreeChanged):
                return .notice(Notice(
                    title: String(localized: "Submodule", comment: "Title shown in a diff tab for a submodule"),
                    message: submoduleMessage(old: old, new: new, workingTreeChanged: workingTreeChanged),
                    actionTitle: nil
                ))
            }
        }
    }

    static var showDiffTitle: String {
        String(localized: "Show Diff", comment: "Button that shows a diff: computes a large file's diff in a diff tab, or opens the agent's proposed file edit in a diff tab")
    }

    static var cannotShowTitle: String {
        String(localized: "Can’t Show Diff", comment: "Title shown in a diff tab when the diff can't be computed")
    }

    static func failureMessage(_ error: any Error) -> String {
        if error as? RepositoryError == .notAvailable {
            return String(
                localized: "The Git repository isn’t available. Trust the folder, or check that Git is installed.",
                comment: "Message shown in a diff tab when the repository isn't loaded"
            )
        }
        return String(localized: "Git couldn’t read the contents to compare.", comment: "Message shown in a diff tab when reading the contents failed")
    }

    /// ディスクとの比較のタブで、どちらかを読めなかった（T51）
    static var diskComparisonFailureMessage: String {
        String(
            localized: "The file on disk or the editor’s contents couldn’t be read.",
            comment: "Message shown in a tab comparing the editor's unsaved contents with the file on disk, when either side can't be read"
        )
    }

    /// 編集の提案のタブで、ディスク上のファイルを読めなかった（T68）
    static var proposalFailureMessage: String {
        String(
            localized: "The file on disk couldn’t be read.",
            comment: "Message shown in a tab showing the agent's proposed file edit, when the file on disk can't be read"
        )
    }

    /// 両側の大きさ（「（旧 1.2 MB、新 1.3 MB）」）
    static func sizeSuffix(old: Int?, new: Int?) -> String {
        let format = { (size: Int?) -> String in
            size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
                ?? noneText
        }
        return " " + String(
            localized: "(Old: \(format(old)), New: \(format(new)))",
            comment: "Sizes of the two sides of a diff. The arguments are file sizes such as 1.2 MB"
        )
    }

    static func shortID(_ id: ObjectID?) -> String {
        id.map { String($0.hex.prefix(7)) } ?? noneText
    }

    /// 片側がないときの大きさとコミット
    static var noneText: String {
        String(localized: "None", comment: "Shown for the size or commit of a side of a diff that has no contents")
    }

    static func submoduleMessage(old: ObjectID?, new: ObjectID?, workingTreeChanged: Bool) -> String {
        if workingTreeChanged {
            return String(
                localized: "The submodule points to a different commit than \(shortID(old)).",
                comment: "Message shown in a diff tab for a submodule whose working tree is at another commit. The argument is a short commit ID"
            )
        }
        return String(
            localized: "The submodule commit changed from \(shortID(old)) to \(shortID(new)).",
            comment: "Message shown in a diff tab for a submodule whose recorded commit changed. The arguments are short commit IDs"
        )
    }

    // MARK: - 注記（DF-17）

    static func text(of note: DiffNote) -> String {
        switch note {
        case .renamed(let from, let similarity?):
            String(
                localized: "Renamed from \(from.string) (\(similarity)% similar)",
                comment: "Note in a diff tab. The arguments are the original path and the similarity percentage"
            )
        case .renamed(let from, nil):
            String(localized: "Renamed from \(from.string)", comment: "Note in a diff tab. The argument is the original path")
        case .modeChanged(let old, let new):
            String(
                localized: "File mode changed from \(old.description) to \(new.description)",
                comment: "Note in a diff tab. The arguments are Git file modes such as 100644"
            )
        case .encodingDiffers(let old, let new):
            String(
                localized: "Encoding changed from \(name(of: old)) to \(name(of: new))",
                comment: "Note in a diff tab. The arguments are encoding names such as UTF-8 or Shift_JIS"
            )
        case .lineEndingDiffers(let old, let new):
            String(
                localized: "Line endings changed from \(LineEndingBannerText.name(of: old)) to \(LineEndingBannerText.name(of: new))",
                comment: "Note in a diff tab. The arguments are line ending names such as LF or CRLF"
            )
        case .lfsPointer:
            String(
                localized: "Git LFS pointer. The contents of the large file aren’t compared.",
                comment: "Note in a diff tab for a Git LFS pointer file"
            )
        case .approximate:
            String(
                localized: "This diff is approximate because computing it took too long.",
                comment: "Note in a diff tab when the diff computation was cut short"
            )
        case .reviewUnavailable:
            String(
                localized: "This file or its staged content changed after the turn, so you can’t accept or revert its changes here. Use the diff of the unstaged changes.",
                comment: "Note in the diff of an agent turn when its hunks can't be accepted or reverted because the file or the index changed after the turn"
            )
        case .proposalFragment:
            String(
                localized: "The text to replace isn’t in the file exactly once, so only the replaced text is compared.",
                comment: "Note in a diff tab showing the agent's proposed edit, when the edit can't be applied to the file on disk"
            )
        }
    }

    /// エンコーディングと BOM の名前（「UTF-8 (BOM)」）
    static func name(of format: TextFormat) -> String {
        let name = UnsavedChangesAlert.displayName(of: format.encoding)
        return format.hasByteOrderMark
            ? String(localized: "\(name) with BOM", comment: "Encoding name with a byte order mark. The argument is an encoding name such as UTF-8")
            : name
    }

    // MARK: - 比較対象（DF-13）

    static func title(of comparison: DiffComparison) -> String {
        switch comparison {
        case .workingTreeToIndex:
            String(localized: "Working Tree vs. Index", comment: "Comparison in a diff tab: the file on disk compared with the staged version")
        case .indexToHead:
            String(localized: "Index vs. HEAD", comment: "Comparison in a diff tab: the staged version compared with the last commit")
        case .workingTreeToHead:
            String(localized: "Working Tree vs. HEAD", comment: "Comparison in a diff tab: the file on disk compared with the last commit")
        }
    }

    /// ディスクとの比較のタブの見出し（T51）。旧側がディスク、新側がエディタ（Git の比較対象と同じく「新 対 旧」）
    /// ターンの差分で採否を読み替えられないときのボタン（T73）
    static var openUnstagedDiffTitle: String {
        String(
            localized: "Open Unstaged Diff",
            comment: "Button in the diff of an agent turn that opens the diff of the file's unstaged changes, where its hunks can be staged or discarded"
        )
    }

    static var diskComparisonTitle: String {
        String(
            localized: "Editor vs. Disk",
            comment: "Heading in a diff tab that compares the editor's unsaved contents with the file on disk"
        )
    }

    /// 編集の提案のタブの見出し（T68）
    static var proposalTitle: String {
        String(localized: "Proposed Edit", comment: "Heading in a diff tab that shows a file edit proposed by the agent")
    }

    /// バナーの「比較する」（T51。外部変更の衝突のバナーと、差分のタブの未保存の変更のバナー）
    static var compareTitle: String {
        String(
            localized: "Compare",
            comment: "Banner button that opens a diff of the editor's unsaved contents against the file on disk"
        )
    }

    static var comparisonLabel: String {
        String(localized: "Comparison", comment: "Accessibility label of the pop-up button that chooses what a diff tab compares")
    }

    /// 未保存の変更のバナー（K8）
    static var unsavedChangesMessage: String {
        String(
            localized: "This file has unsaved changes. The diff compares the file on disk.",
            comment: "Banner in a diff tab when the file has unsaved changes in an editor tab"
        )
    }

    /// 作業ツリー側を含む比較で、エディタのタブに未保存の変更があるか。比較対象のないタブ（ディスクとの比較。T51）では出さない
    static func showsUnsavedBanner(comparison: DiffComparison?, editorHasUnsavedChanges: Bool) -> Bool {
        (comparison?.includesWorkingTree ?? false) && editorHasUnsavedChanges
    }

    // MARK: - タブ

    /// タブの読み上げのラベル（「a.txt、差分」）
    static func tabAccessibilityLabel(name: String) -> String {
        String(localized: "\(name), Diff", comment: "Accessibility label of a diff tab. The argument is the file name")
    }

    /// ワークスペースの外の差分のタブの読み上げのラベル（「README.md、差分、ワークスペースの外」。T55）
    static func outsideWorkspaceTabAccessibilityLabel(name: String) -> String {
        String(
            localized: "\(name), Diff, Outside Workspace",
            comment: "Accessibility label of a diff tab for a file outside the opened folder (in the same Git repository). The argument is the file name"
        )
    }

    /// ワークスペースの外の差分のタブのツールチップ（「docs/README.md — ワークスペースの外」。T55）
    static func outsideWorkspaceHelp(path: String) -> String {
        String(
            localized: "\(path) — Outside Workspace",
            comment: "Tooltip of a diff tab for a file outside the opened folder (in the same Git repository). The argument is the path from the repository root"
        )
    }

    /// ターンの差分のタブの見出し（T70）
    static func turnChangeTitle(_ scope: TurnChangeTarget.Scope) -> String {
        switch scope {
        case .turn:
            String(localized: "Changes in This Turn", comment: "Heading in a diff tab that shows what an agent turn changed in a file")
        case .session:
            String(localized: "Changes in This Session", comment: "Heading in a diff tab that shows what the whole agent session changed in a file")
        }
    }

    /// ターンの差分のタブの読み上げのラベル（「a.txt、ターンでの変更」。T70）
    static func turnChangeTabAccessibilityLabel(name: String, isSession: Bool) -> String {
        isSession
            ? String(
                localized: "\(name), Changes in Session",
                comment: "Accessibility label of a tab showing what the whole agent session changed in a file. The argument is the file name"
            )
            : String(
                localized: "\(name), Changes in Turn",
                comment: "Accessibility label of a tab showing what an agent turn changed in a file. The argument is the file name"
            )
    }

    /// 編集の提案のタブの読み上げのラベル（「a.txt、編集の提案」。T68）
    static func proposalTabAccessibilityLabel(name: String) -> String {
        String(
            localized: "\(name), Proposed Edit",
            comment: "Accessibility label of a tab showing a file edit proposed by the agent. The argument is the file name"
        )
    }

    /// ディスクとの比較のタブの読み上げのラベル（「a.txt、ディスクとの比較」。T51）
    static func diskComparisonTabAccessibilityLabel(name: String) -> String {
        String(
            localized: "\(name), Disk Comparison",
            comment: "Accessibility label of a tab comparing the editor's unsaved contents with the file on disk. The argument is the file name"
        )
    }
}
