import AppKit
import WorkspaceKit
import os

/// エラーをユーザーに見せる文言にして、アラートで知らせる（設計書 9 章）。
///
/// パッケージはユーザーに見せる文字列を持たないので、エラーを文言にするのはここだけにする。
/// フォルダを開けなかったときのエラー（アラート）と、ファイルを開けなかったときの文言（タブの中に出す。T11）、
/// ファイルを保存できなかったときの文言（T12。`UnsavedChangesPrompting.reportSaveFailure` がシートで出す）、
/// 自動保存できなかったときの文言（T13。タブのバナーに出す）を扱う。
/// 対応するエラーは後続のタスクで足す。
struct ErrorPresenter {
    /// アラートに出す文言。
    nonisolated struct Content: Equatable {
        var message: String
        var informativeText: String
    }

    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.error")

    /// `error` を知らせる。`window` を渡せばそのウィンドウのシートとして、渡さなければアプリ全体のアラートとして出す。
    /// キャンセルは知らせない。
    func present(_ error: any Error, for window: NSWindow? = nil) {
        guard let content = Self.content(for: error) else { return }
        logger.error("Presenting error: \(String(describing: error), privacy: .private)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = content.message
        alert.informativeText = content.informativeText
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// `error` の文言。知らせないエラー（キャンセル）なら nil。
    static func content(for error: any Error) -> Content? {
        if error is CancellationError { return nil }
        switch error {
        case let error as WorkspaceFolder.ResolutionError:
            return folderContent(for: error)
        default:
            return Content(
                message: String(localized: "The operation couldn’t be completed.", comment: "Alert title for an unexpected error"),
                informativeText: error.localizedDescription
            )
        }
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

    private static func couldNotOpenMessage(name: String) -> String {
        String(localized: "“\(name)” couldn’t be opened.", comment: "Alert title when a folder couldn't be opened. The argument is the folder or file name")
    }

    private static func displayName(of url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? url.path(percentEncoded: false) : name
    }
}
