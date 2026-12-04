import AppKit
import GitCLI
import GitKit
import WorkspaceKit
import os

/// ファイル操作の種類（T14、T15）。失敗の文言の題を決める
nonisolated enum FileOperationKind: Equatable {
    case createFile
    case createFolder
    case rename
    case duplicate
    case moveToTrash
    /// ツリー内のドラッグでの移動（T15）
    case move
    /// ツリー内の Option ドラッグとペーストでのコピー（T15）
    case copy
}

/// エラーをユーザーに見せる文言にして、アラートで知らせる（設計書 9 章）。
///
/// パッケージはユーザーに見せる文字列を持たないので、エラーを文言にするのはここだけにする。
/// フォルダを開けなかったときのエラー（アラート）と、ファイルを開けなかったときの文言（タブの中に出す。T11）、
/// ファイルを保存できなかったときの文言（T12。`UnsavedChangesPrompting.reportSaveFailure` がシートで出す）、
/// 自動保存できなかったときの文言（T13。タブのバナーに出す）、ファイル操作の失敗の文言（T14。シートで出す）を扱う。
/// 対応するエラーは後続のタスクで足す。
struct ErrorPresenter {
    /// アラートに出す文言。
    nonisolated struct Content: Equatable {
        var message: String
        var informativeText: String
        /// 「詳細を表示」で開く文字（git の出力など。GIT-08）。nil なら出さない
        var details: String?

        init(message: String, informativeText: String, details: String? = nil) {
            self.message = message
            self.informativeText = informativeText
            self.details = details
        }
    }

    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.error")

    /// `error` を知らせる。`window` を渡せばそのウィンドウのシートとして、渡さなければアプリ全体のアラートとして出す。
    /// キャンセルは知らせない。
    func present(_ error: any Error, for window: NSWindow? = nil) {
        guard let content = Self.content(for: error) else { return }
        logger.error("Presenting error: \(String(describing: error), privacy: .private)")
        present(content, for: window)
    }

    /// 文言を知らせる。詳細があれば、アラートに「詳細を表示」を付ける（設計書 9 章。GIT-08）
    func present(_ content: Content, for window: NSWindow? = nil) {
        let alert = Self.makeAlert(content)
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// アラートを作る。詳細があれば付属のビューに「詳細を表示」を置く
    static func makeAlert(_ content: Content) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = content.message
        alert.informativeText = content.informativeText
        if let details = content.details {
            alert.accessoryView = ErrorDetailsView(details: details) { [weak alert] in alert?.layout() }
        }
        return alert
    }

    /// `error` の文言。知らせないエラー（キャンセル）なら nil。
    static func content(for error: any Error) -> Content? {
        if error is CancellationError { return nil }
        switch error {
        case let error as WorkspaceFolder.ResolutionError:
            return folderContent(for: error)
        case GitIndexError.lineEditingUnsupported(let path, let limitation):
            return lineEditingContent(path: path, limitation: limitation)
        case let error as GitError:
            return gitContent(
                message: String(localized: "The Git operation couldn’t be completed.", comment: "Alert title when a Git command failed"),
                error: error
            )
        default:
            return Content(
                message: String(localized: "The operation couldn’t be completed.", comment: "Alert title for an unexpected error"),
                informativeText: error.localizedDescription
            )
        }
    }

    /// 選択単位のステージ・アンステージ・破棄を許さないファイル（T46。設計書 5.3 の T35 で決めたこと）
    private static func lineEditingContent(path: RepoPath, limitation: LineEditingLimitation) -> Content {
        let name = path.string.split(separator: "/").last.map(String.init) ?? path.string
        let reason: String = switch limitation {
        case .filter(let driver):
            String(
                localized: "The file is processed by the “\(driver)” filter (such as Git LFS), so its lines can’t be changed separately. Stage, unstage, or discard the whole file in the Changes navigator.",
                comment: "Alert detail when selected lines can't be staged because the file has a Git filter attribute. The argument is the filter driver name"
            )
        case .submodule:
            String(localized: "Submodules can only be staged or unstaged as a whole.", comment: "Alert detail when selected lines can't be staged because the item is a submodule")
        case .symbolicLink:
            String(localized: "Symbolic links can only be staged, unstaged, or discarded as a whole.", comment: "Alert detail when selected lines can't be staged because the item is a symbolic link")
        case .conflict:
            String(
                localized: "The file has merge conflicts. Resolve them, then stage the whole file.",
                comment: "Alert detail when selected lines can't be staged because the file has merge conflicts"
            )
        case .pathNotUTF8:
            String(
                localized: "The file name can’t be passed to Git line by line. Stage, unstage, or discard the whole file in the Changes navigator.",
                comment: "Alert detail when selected lines can't be staged because the path is not valid UTF-8"
            )
        case .encodingChanged:
            String(
                localized: "The file’s encoding differs between the two versions (for example, UTF-8 and UTF-16), so its lines can’t be changed separately. Stage, unstage, or discard the whole file in the Changes navigator.",
                comment: "Alert detail when selected lines can't be staged because the file's encoding changed between the two sides of the diff (for example, between UTF-8 and UTF-16)"
            )
        }
        return Content(
            message: String(
                localized: "Part of “\(name)” can’t be staged, unstaged, or discarded.",
                comment: "Alert title when selected changes in a diff can't be staged, unstaged, or discarded separately from the rest of the file. The argument is the file name"
            ),
            informativeText: reason
        )
    }

    private static func folderContent(for error: WorkspaceFolder.ResolutionError) -> Content {
        switch error {
        case .notAFileURL(let url):
            return Content(
                message: couldNotOpenMessage(name: url.absoluteString),
                informativeText: String(localized: "Only folders on this Mac can be opened.", comment: "Alert detail when the URL is not a local file")
            )
        case .unreachable(let url):
            return Content(
                message: couldNotOpenMessage(name: displayName(of: url)),
                informativeText: String(localized: "The folder doesn’t exist, or you don’t have permission to access it.", comment: "Alert detail when the folder is missing or inaccessible")
            )
        case .notAFolder(let url):
            return Content(
                message: couldNotOpenMessage(name: displayName(of: url)),
                informativeText: String(localized: "Only folders can be opened. To open a file, open the folder that contains it.", comment: "Alert detail when a file was given instead of a folder")
            )
        }
    }

    /// ファイルを開けなかったとき（T11）の文言。タブの中に出す（アラートにしない。設計書 8.1）
    static func content(forOpening name: String, error: WorkspaceError) -> Content {
        let detail: String = switch error {
        case .itemNotFound:
            String(localized: "The file doesn’t exist.", comment: "Shown in a tab when the file to open is missing")
        case .permissionDenied:
            String(localized: "You don’t have permission to read the file.", comment: "Shown in a tab when the file can't be read because of permissions")
        case .fileTooLarge(_, let size):
            String(
                localized: "The file is too large to open (\(size.formatted(.byteCount(style: .file)))).",
                comment: "Shown in a tab when the file is over the size limit. The argument is the file size, such as “300 MB”"
            )
        case .notARegularFile:
            String(localized: "The item isn’t a regular file.", comment: "Shown in a tab when the item to open is not a regular file")
        case .modifiedOnDisk:
            String(localized: "The file kept changing while it was being read. Try opening it again.", comment: "Shown in a tab when the file changed repeatedly while it was being read")
        default:
            String(localized: "A file system error occurred.", comment: "Shown in a tab when the file couldn't be read for another reason")
        }
        return Content(message: couldNotOpenMessage(name: name), informativeText: detail)
    }

    /// 保存できなかったとき（T12）の文言。そのウィンドウのシートで出す（設計書 2.2）。保存できたかキャンセルなら nil。
    /// 文書は未保存のまま残るので、そのことを 2 段落目で伝える
    static func content(forSaving name: String, result: DocumentSaveResult) -> Content? {
        guard let reason = saveFailureReason(for: result) else { return nil }
        let kept = String(
            localized: "Your changes are still in the editor.",
            comment: "Second paragraph of the alert shown when a file couldn't be saved"
        )
        return Content(
            message: String(localized: "“\(name)” couldn’t be saved.", comment: "Alert title when a file couldn't be saved. The argument is the file name"),
            informativeText: [reason, kept].joined(separator: "\n\n")
        )
    }

    /// 自動保存できなかったとき（T13）の文言。そのタブのバナーに出す（シートにしない。設計書 2.2）
    static func autosaveFailureMessage(name: String, result: DocumentSaveResult) -> String {
        let message = String(
            localized: "“\(name)” couldn’t be saved automatically.",
            comment: "Banner above the editor when the file couldn't be saved automatically. The argument is the file name"
        )
        guard let reason = saveFailureReason(for: result) else { return message }
        return message + " " + reason
    }

    /// 保存できなかった理由の文。保存できたかキャンセルなら nil
    private static func saveFailureReason(for result: DocumentSaveResult) -> String? {
        switch result {
        case .saved, .cancelled:
            return nil
        case .conflict:
            return String(
                localized: "The file was changed on disk after it was last opened or saved, so it wasn’t overwritten.",
                comment: "Alert detail when a file couldn't be saved because it changed on disk"
            )
        case .missing:
            return String(
                localized: "The file no longer exists. It may have been moved, renamed, or deleted.",
                comment: "Alert detail when a file couldn't be saved because it no longer exists"
            )
        case .unrepresentableCharacters:
            return String(
                localized: "The text contains characters that can’t be saved.",
                comment: "Alert detail when a file couldn't be saved because some characters can't be encoded"
            )
        case .failed(let error):
            return saveFailureReason(for: error)
        }
    }

    private static func saveFailureReason(for error: WorkspaceError) -> String {
        switch error {
        case .permissionDenied:
            String(localized: "You don’t have permission to write to the file.", comment: "Alert detail when a file couldn't be saved because of permissions")
        case .itemNotFound:
            // 「保存して作り直す」で、元のフォルダがなかった（T13。通常の保存では .missing になる）
            String(
                localized: "The folder that contained the file no longer exists.",
                comment: "Alert detail when a file that is no longer on disk couldn't be re-created because its folder is gone"
            )
        case .notARegularFile:
            String(localized: "The item isn’t a regular file.", comment: "Shown in a tab when the item to open is not a regular file")
        case .fileSystemFailed(_, errno: ENOSPC):
            String(localized: "There isn’t enough space on the disk.", comment: "Alert detail when a file couldn't be saved because the disk is full")
        case .fileSystemFailed(_, errno: EROFS):
            String(localized: "The volume is read-only.", comment: "Alert detail when a file couldn't be saved because the volume is read-only")
        default:
            String(localized: "A file system error occurred while writing the file.", comment: "Alert detail when a file couldn't be saved for another reason")
        }
    }

    /// ファイル操作（T14）が失敗したときの文言。そのウィンドウのシートで出す（設計書 2.5）。
    ///
    /// - Parameter name: 作成では作ろうとしたフォルダの名前、それ以外では操作した項目の名前
    static func content(forFileOperation operation: FileOperationKind, name: String, error: any Error) -> Content {
        let message: String = switch operation {
        case .createFile:
            String(localized: "The file couldn’t be created in “\(name)”.", comment: "Alert title when a new file couldn't be created. The argument is the folder name")
        case .createFolder:
            String(localized: "The folder couldn’t be created in “\(name)”.", comment: "Alert title when a new folder couldn't be created. The argument is the name of the folder that would contain it")
        case .rename:
            String(localized: "“\(name)” couldn’t be renamed.", comment: "Alert title when an item couldn't be renamed. The argument is the item name")
        case .duplicate:
            String(localized: "“\(name)” couldn’t be duplicated.", comment: "Alert title when an item couldn't be duplicated. The argument is the item name")
        case .moveToTrash:
            String(localized: "“\(name)” couldn’t be moved to the Trash.", comment: "Alert title when an item couldn't be moved to the Trash. The argument is the item name")
        case .move:
            String(localized: "“\(name)” couldn’t be moved.", comment: "Alert title when an item couldn't be moved to another folder in the file tree. The argument is the item name")
        case .copy:
            String(localized: "“\(name)” couldn’t be copied.", comment: "Alert title when an item couldn't be copied (Option-drag or paste) in the file tree. The argument is the item name")
        }
        guard let error = error as? WorkspaceError else {
            return Content(message: message, informativeText: error.localizedDescription)
        }
        // 移動は上書きしない（T15。設計書 2.5）。名前を選び直す操作ではないので、移動先にあることを伝える
        if operation == .move, case .itemExists = error {
            return Content(message: message, informativeText: String(
                localized: "An item with the same name already exists in the destination folder.",
                comment: "Alert detail when an item couldn't be moved because the destination folder has an item with the same name"
            ))
        }
        return Content(message: message, informativeText: fileOperationFailureReason(for: error))
    }

    private static func fileOperationFailureReason(for error: WorkspaceError) -> String {
        switch error {
        case .invalidName(.empty):
            String(localized: "The name can’t be empty.", comment: "Alert detail when an item couldn't be renamed because the name is empty")
        case .invalidName(.invalidCharacter):
            String(localized: "The name can’t contain “/”.", comment: "Alert detail when an item couldn't be renamed because the name contains a slash")
        case .invalidName(.reserved):
            String(localized: "The names “.” and “..” can’t be used.", comment: "Alert detail when an item couldn't be renamed to . or ..")
        case .invalidName(.tooLong):
            String(localized: "The name is too long.", comment: "Alert detail when an item couldn't be renamed because the name is over 255 bytes")
        case .invalidName(.alreadyExists(let existing)):
            nameTakenReason(existing)
        case .itemExists(let path):
            nameTakenReason(path.name)
        case .itemNotFound:
            String(localized: "The item no longer exists.", comment: "Alert detail when a file operation failed because the item is gone")
        case .permissionDenied:
            String(localized: "You don’t have the required permission.", comment: "Alert detail when a file operation failed because of permissions")
        case .trashUnavailable:
            String(localized: "The volume doesn’t support the Trash.", comment: "Alert detail when an item couldn't be moved to the Trash because the volume has no Trash")
        case .fileSystemFailed(_, errno: ENOSPC):
            String(localized: "There isn’t enough space on the disk.", comment: "Alert detail when a file couldn't be saved because the disk is full")
        case .fileSystemFailed(_, errno: EROFS):
            String(localized: "The volume is read-only.", comment: "Alert detail when a file couldn't be saved because the volume is read-only")
        default:
            String(localized: "A file system error occurred while changing the item.", comment: "Alert detail when a file operation failed for another reason")
        }
    }

    /// 名前の衝突（Finder と同じ文）
    private static func nameTakenReason(_ name: String) -> String {
        String(
            localized: "The name “\(name)” is already taken. Choose a different name.",
            comment: "Alert detail when an item couldn't be created or renamed because the name is used by another item. The argument is the name"
        )
    }

    private static func couldNotOpenMessage(name: String) -> String {
        String(localized: "“\(name)” couldn’t be opened.", comment: "Alert title when a folder couldn't be opened. The argument is the folder or file name")
    }

    private static func displayName(of url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? url.path(percentEncoded: false) : name
    }
}
