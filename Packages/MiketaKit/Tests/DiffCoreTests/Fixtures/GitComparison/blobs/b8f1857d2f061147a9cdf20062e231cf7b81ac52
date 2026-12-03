import AppKit
import LocalHost
import WorkspaceKit

/// ファイルのコマンド（Finder に表示、パスのコピー。仕様 FT-05。デフォルトのアプリで開く。ED-06）が使う、
/// システムとのやりとり（設計書 2.5、8.1）。
///
/// アプリは `WorkspaceWindowManager` から各ウィンドウに渡す。テストは名前つきの専用のペーストボードと、
/// Finder やほかのアプリを開かない処理を渡す（ユーザーのクリップボードと Finder に触れない）。
struct FileCommandEnvironment {
    /// パスのコピーで書くペーストボード
    var pasteboard: NSPasteboard
    /// Finder に表示する。複数のときはすべてを選択した状態で表示する
    var revealInFinder: @MainActor ([URL]) -> Void
    /// デフォルトのアプリで開く（バイナリの案内。仕様 ED-06、T11）
    var openWithDefaultApp: @MainActor (URL) -> Void = { url in
        NSWorkspace.shared.open(url)
    }
    /// ファイル操作（T14）の確認と失敗の知らせ。テストでは画面に出さない偽物に差し替える
    var fileOperationPrompter: any FileOperationPrompting = FileOperationAlert()

    /// 一般のペーストボードと、NSWorkspace による Finder に表示（AppleScript は使わない。仕様 10.8）
    static func live(pasteboard: NSPasteboard = .general) -> FileCommandEnvironment {
        FileCommandEnvironment(pasteboard: pasteboard) { urls in
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }
}

/// ファイルのコマンドの名前。メインメニュー（`MainMenuBuilder`）とツリーのコンテキストメニューで同じものを使う
enum FileCommandTitles {
    static var newFile: String {
        String(localized: "New File", comment: "File menu and file tree context menu item that creates an empty file")
    }

    static var newFolder: String {
        String(localized: "New Folder", comment: "File menu and file tree context menu item that creates a folder")
    }

    static var rename: String {
        String(localized: "Rename", comment: "File menu and file tree context menu item that starts editing the name of the selected item")
    }

    static var duplicate: String {
        String(localized: "Duplicate", comment: "File menu and file tree context menu item that copies the selected items in the same folder")
    }

    static var moveToTrash: String {
        String(localized: "Move to Trash", comment: "File menu and file tree context menu item, and the button of the alert that confirms it")
    }

    static var openInTab: String {
        String(localized: "Open in Tab", comment: "File menu and file tree context menu item that opens the selected files in pinned tabs")
    }

    static var showInFinder: String {
        String(localized: "Show in Finder", comment: "File menu and file tree context menu item")
    }

    static var quickLook: String {
        String(localized: "Quick Look", comment: "File menu and file tree context menu item that toggles the Quick Look panel")
    }

    static var copyPath: String {
        String(localized: "Copy Path", comment: "Edit menu and file tree context menu item that copies the absolute paths of the selected files")
    }

    static var copyRelativePath: String {
        String(localized: "Copy Relative Path", comment: "Edit menu and file tree context menu item that copies the paths of the selected files relative to the workspace folder")
    }
}

/// ワークスペースのパスから、手元の絶対パスと URL を作る（設計書 3.5）。
///
/// 絶対パスは、ルートの正規化パスと相対パスの文字列をつなぐ。`URL.path` を通すと名前が NFD に変わるため。
struct WorkspaceFileLocator: Equatable {
    /// ルートの絶対パス（`realpath(3)` で正規化したもの）
    let rootPath: String

    init(rootPath: String) {
        self.rootPath = rootPath
    }

    /// セッションのホストがローカルなら、その正規化したルート。そうでなければセッションのルートの URL のパス
    init(session: WorkspaceSession) {
        if let host = session.host as? LocalWorkspaceHost {
            rootPath = host.rootPath
        } else {
            rootPath = session.rootURL.path(percentEncoded: false)
        }
    }

    /// 項目の絶対パス
    func absolutePath(for path: WorkspacePath) -> String {
        guard !path.isRoot else { return rootPath }
        return rootPath.hasSuffix("/") ? rootPath + path.description : rootPath + "/" + path.description
    }

    /// 項目のファイル URL（Quick Look、Finder に表示に使う）
    func fileURL(for path: WorkspacePath) -> URL {
        URL(filePath: absolutePath(for: path), directoryHint: .inferFromPath)
    }
}

/// パスのコピーで書く文字列（仕様 FT-05）。複数のときは渡した順（表示順）に改行で区切り、末尾に改行を付けない
enum FileTreePathText {
    static func absolutePaths(_ paths: [WorkspacePath], locator: WorkspaceFileLocator) -> String {
        paths.map(locator.absolutePath(for:)).joined(separator: "\n")
    }

    static func relativePaths(_ paths: [WorkspacePath]) -> String {
        paths.map(\.description).joined(separator: "\n")
    }
}
