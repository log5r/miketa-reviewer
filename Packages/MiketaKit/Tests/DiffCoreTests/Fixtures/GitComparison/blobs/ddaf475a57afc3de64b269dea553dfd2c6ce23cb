import AppKit
import os

/// エラーをユーザーに見せる文言にして、アラートで知らせる（設計書 9 章）。
///
/// パッケージはユーザーに見せる文字列を持たないので、エラーを文言にするのはここだけにする。
/// 現時点では、フォルダを開けなかったときのエラーだけを扱う。対応するエラーは後続のタスクで足す。
struct ErrorPresenter {
    /// アラートに出す文言。
    struct Content: Equatable {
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

    private static func couldNotOpenMessage(name: String) -> String {
        String(localized: "“\(name)” couldn’t be opened.", comment: "Alert title when a folder couldn't be opened. The argument is the folder or file name")
    }

    private static func displayName(of url: URL) -> String {
        let name = url.lastPathComponent
        return name.isEmpty ? url.path(percentEncoded: false) : name
    }
}
