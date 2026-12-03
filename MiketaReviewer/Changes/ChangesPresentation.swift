import AppKit
import GitCLI
import GitKit
import WorkspaceKit

/// 「変更」ナビゲータに出す文言（T40。設計書 2.3。仕様 GIT-01、NFR-09）。
///
/// 状態は文字と言葉で示し、色に頼らない。読み上げのラベルもここで作る
nonisolated enum ChangesPresentation {
    /// ナビゲータの名前（切り替えのヘルプタグ、メニュー、読み上げ）
    static var navigatorTitle: String {
        String(localized: "Changes", comment: "Name of the navigator that lists changed files")
    }

    static func title(of group: ChangeGroup) -> String {
        switch group {
        case .conflicted: String(localized: "Conflicts", comment: "Group in the Changes navigator for files with merge conflicts")
        case .staged: String(localized: "Staged", comment: "Group in the Changes navigator for changes staged for the next commit")
        case .unstaged: String(localized: "Unstaged", comment: "Group in the Changes navigator for changes not staged yet")
        case .untracked: String(localized: "Untracked", comment: "Group in the Changes navigator for files Git doesn’t track")
        }
    }

    /// 行の右端に出す状態の 1 文字（git の short status と同じ文字）
    static func letter(of kind: ChangeItemKind) -> String {
        switch kind {
        case .modified: "M"
        case .typeChanged: "T"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .untracked: "?"
        case .conflict: "U"
        }
    }

    /// 状態の言葉（読み上げとヘルプタグ）
    static func name(of kind: ChangeItemKind) -> String {
        switch kind {
        case .modified: String(localized: "Modified", comment: "Change status of a file")
        case .typeChanged: String(localized: "Type Changed", comment: "Change status of a file whose type changed, for example from a file to a symbolic link")
        case .added: String(localized: "Added", comment: "Change status of a file")
        case .deleted: String(localized: "Deleted", comment: "Change status of a file")
        case .renamed: String(localized: "Renamed", comment: "Change status of a file")
        case .copied: String(localized: "Copied", comment: "Change status of a file")
        case .untracked: String(localized: "Untracked", comment: "Change status of a file Git doesn’t track")
        case .conflict(let conflict): conflictName(conflict)
        }
    }

    private static func conflictName(_ kind: ConflictKind) -> String {
        switch kind {
        case .bothModified: String(localized: "Conflict: Both Modified", comment: "Change status of a file with a merge conflict")
        case .bothAdded: String(localized: "Conflict: Both Added", comment: "Change status of a file with a merge conflict")
        case .bothDeleted: String(localized: "Conflict: Both Deleted", comment: "Change status of a file with a merge conflict")
        case .addedByUs: String(localized: "Conflict: Added by Us", comment: "Change status of a file with a merge conflict")
        case .addedByThem: String(localized: "Conflict: Added by Them", comment: "Change status of a file with a merge conflict")
        case .deletedByUs: String(localized: "Conflict: Deleted by Us", comment: "Change status of a file with a merge conflict")
        case .deletedByThem: String(localized: "Conflict: Deleted by Them", comment: "Change status of a file with a merge conflict")
        }
    }

    /// 行に出すファイル名（パスの最後の要素）
    static func fileName(of path: RepoPath) -> String {
        let text = path.string.hasSuffix("/") ? String(path.string.dropLast()) : path.string
        return text.split(separator: "/").last.map(String.init) ?? text
    }

    /// 行に出す親のフォルダ（リポジトリの根からのパス）。根のファイルは空
    static func folder(of path: RepoPath) -> String {
        let text = path.string.hasSuffix("/") ? String(path.string.dropLast()) : path.string
        guard let slash = text.lastIndex(of: "/") else { return "" }
        return String(text[..<slash])
    }

    /// 状態の言葉。名前変更とコピーは元のパスを含める
    static func statusDescription(of item: ChangeItem) -> String {
        guard let original = item.originalPath else { return name(of: item.kind) }
        return switch item.kind {
        case .copied:
            String(localized: "Copied from “\(original.string)”", comment: "Change status of a copied file. The argument is the original path")
        default:
            String(localized: "Renamed from “\(original.string)”", comment: "Change status of a renamed file. The argument is the original path")
        }
    }

    /// 行の読み上げのラベル（「ファイル名、状態、グループ」）
    static func accessibilityLabel(of item: ChangeItem) -> String {
        let name = fileName(of: item.path)
        let status = statusDescription(of: item)
        let group = title(of: item.group)
        return String(localized: "\(name), \(status), \(group)", comment: "Accessibility label of a file in the Changes navigator. The arguments are the file name, its change status, and its group")
    }

    /// 行のヘルプタグ（リポジトリのパスと状態）
    static func toolTip(of item: ChangeItem) -> String {
        "\(item.path.string)\n\(statusDescription(of: item))"
    }

    static var noChanges: String {
        String(localized: "No Changes", comment: "Shown in the Changes navigator when the working tree has no changes")
    }

    static var refreshFailed: String {
        String(localized: "Couldn’t update the status.", comment: "Shown at the bottom of the Changes navigator when reading the Git status failed after it was read once")
    }

    // MARK: - 状態ごとの表示

    /// 一覧の代わりに出す表示
    struct Placeholder: Equatable {
        enum Button: Equatable {
            /// 「フォルダを信頼…」（ウィンドウの `trustWorkspace(_:)`）
            case trust
            /// 「Git リポジトリを作成」（`RepositoryModel.initializeRepository()`）
            case createRepository
        }

        var title: String
        var message: String?
        var button: Button?
        var showsProgress = false
    }

    /// `state` で一覧の代わりに出すもの。一覧を出す（読み込み済み）なら nil
    static func placeholder(for state: RepositoryState) -> Placeholder? {
        switch state {
        case .unchecked, .loading:
            Placeholder(title: String(localized: "Loading…", comment: "Shown in the Changes navigator while reading the Git status"), showsProgress: true)
        case .restricted:
            Placeholder(
                title: String(localized: "Restricted Mode", comment: "Title shown in the Changes navigator in Restricted Mode"),
                message: String(localized: "MiketaReviewer doesn’t run Git in this folder until you trust it.", comment: "Explanation shown in the Changes navigator in Restricted Mode"),
                button: .trust
            )
        case .notRepository:
            Placeholder(
                title: String(localized: "Not a Git Repository", comment: "Title shown in the Changes navigator when the folder isn’t in a Git repository"),
                message: String(localized: "Create a Git repository to keep track of changes to the files in this folder.", comment: "Explanation shown in the Changes navigator when the folder isn’t in a Git repository"),
                button: .createRepository
            )
        case .unavailable(let error):
            unavailablePlaceholder(for: error)
        case .loaded:
            nil
        }
    }

    private static func unavailablePlaceholder(for error: any Error) -> Placeholder {
        switch error as? GitError {
        case .gitNotFound?:
            Placeholder(
                title: String(localized: "Git Not Found", comment: "Title shown in the Changes navigator when Git isn’t installed"),
                message: String(localized: "Install the Command Line Tools for Xcode to use Git. In Terminal, run “xcode-select --install”.", comment: "Explanation shown in the Changes navigator when Git isn’t installed")
            )
        case .gitNotRunnable(let url)?:
            Placeholder(
                title: String(localized: "Git Can’t Be Run", comment: "Title shown in the Changes navigator when the chosen Git can’t be run"),
                message: String(localized: "“\(url.path(percentEncoded: false))” isn’t a Git that MiketaReviewer can run.", comment: "Explanation shown in the Changes navigator when the chosen Git can’t be run. The argument is the path")
            )
        case .gitUnsupported(_, let version)?:
            Placeholder(
                title: String(localized: "Git Is Too Old", comment: "Title shown in the Changes navigator when Git is older than the minimum version"),
                message: gitTooOldMessage(found: version)
            )
        default:
            Placeholder(
                title: String(localized: "Can’t Read the Repository", comment: "Title shown in the Changes navigator when the Git status can’t be read"),
                message: String(localized: "Git couldn’t read the status of this folder.", comment: "Explanation shown in the Changes navigator when the Git status can’t be read")
            )
        }
    }

    static func gitTooOldMessage(found version: String?) -> String {
        let minimum = GitVersion.minimum.description
        if let version {
            return String(localized: "MiketaReviewer needs Git \(minimum) or later. Found: \(version).", comment: "Explanation shown when Git is too old. The arguments are the minimum version and the found version line")
        }
        return String(localized: "MiketaReviewer needs Git \(minimum) or later, but couldn’t find out the version of the Git it found.", comment: "Explanation shown when the Git version can’t be read. The argument is the minimum version")
    }

    // MARK: - 破棄の確認（K7、K8）

    /// 破棄の確認のアラートの文言
    struct DiscardConfirmation: Equatable {
        var message: String
        var informativeText: String
    }

    /// - Parameters:
    ///   - items: 破棄する行（`ChangeAction.discard.targets(in:)` の結果）
    ///   - unsavedDocumentNames: 対象のうち、未保存の変更がある開いている文書の名前
    static func discardConfirmation(for items: [ChangeItem], unsavedDocumentNames: [String]) -> DiscardConfirmation {
        let message = if items.count == 1 {
            String(localized: "Discard changes to “\(fileName(of: items[0].path))”?", comment: "Title of the alert shown before discarding changes to one file. The argument is the file name")
        } else {
            String(localized: "Discard changes to \(items.count) files?", comment: "Title of the alert shown before discarding changes to several files")
        }
        var paragraphs = [String(
            localized: "Unstaged changes go back to the staged content, or to the last commit if nothing is staged. Untracked files are moved to the Trash. MiketaReviewer records a snapshot of the files before discarding.",
            comment: "Explanation in the alert shown before discarding changes"
        )]
        if !unsavedDocumentNames.isEmpty {
            let names = ListFormatter.localizedString(byJoining: unsavedDocumentNames.map { "“\($0)”" })
            paragraphs.append(String(
                localized: "Open files with unsaved changes: \(names). After discarding, they’ll differ from the files on disk.",
                comment: "Note in the discard alert about open documents with unsaved changes. The argument is a list of file names"
            ))
        }
        return DiscardConfirmation(message: message, informativeText: paragraphs.joined(separator: "\n\n"))
    }

    static var discardButtonTitle: String {
        String(localized: "Discard Changes", comment: "Destructive button in the alert shown before discarding changes")
    }

    /// 破棄の後に、スナップショットから除いたファイルを知らせる文言。除いたものがなければ nil
    static func snapshotExclusionNotice(for snapshot: Snapshot?) -> DiscardConfirmation? {
        guard let snapshot, !snapshot.excluded.isEmpty else { return nil }
        let names = ListFormatter.localizedString(byJoining: snapshot.excluded.prefix(5).map { "“\($0.path.string)”" })
        return DiscardConfirmation(
            message: String(localized: "Some files weren’t recorded in the snapshot.", comment: "Title of the alert shown after discarding when some files were left out of the snapshot"),
            informativeText: String(
                localized: "Files larger than 10 MB and nested repositories aren’t recorded, so they can’t be restored from the snapshot: \(names).",
                comment: "Explanation of files left out of the snapshot. The argument is a list of paths"
            )
        )
    }
}
