import AppKit
import LocalHost
import WorkspaceKit

/// ファイルのコマンド（Finder に表示、パスのコピー。仕様 FT-05。デフォルトのアプリで開く。ED-06）が使う、
/// システムとのやりとり（設計書 2.5、8.1）。
///
/// アプリは `WorkspaceWindowManager` から各ウィンドウに渡す。テストは名前つきの専用のペーストボードと、
/// Finder やほかのアプリを開かない処理を渡す（ユーザーのクリップボードと Finder に触れない）。
struct FileCommandEnvironment {
    /// パスのコピーと、ツリーのコピー＆ペースト（T15）で読み書きするペーストボード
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

    /// 編集メニューの標準の「コピー」と同じ項目（ツリーでは選んだ項目をコピーする。T15、T24）
    static var copy: String {
        String(localized: "Copy", comment: "Edit menu and file tree context menu item")
    }

    /// 編集メニューの標準の「ペースト」と同じ項目（ツリーではコピーした項目を貼り付ける。T15、T24）
    static var paste: String {
        String(localized: "Paste", comment: "Edit menu and file tree context menu item")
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

    /// 項目のファイル URL（Quick Look、Finder に表示、ペーストボード、ドラッグに使う）
    func fileURL(for path: WorkspacePath) -> URL {
        URL(filePath: absolutePath(for: path), directoryHint: .inferFromPath)
    }

    /// ファイル URL に当たるワークスペースのパス（ペースト。T15）。ワークスペースの外かファイル URL でなければ nil。
    ///
    /// ルートの絶対パスとの要素ごとの比較で決め、ディスクを読まない（シンボリックリンクは解決しない。ツリーのリンクの行の
    /// URL はリンクそのものを指す）。要素は `String` の等しさ（正準等価）で比べるので、URL が名前を NFD にしていても一致する。
    /// `.` と `..` は文字列のまま畳む（`standardizedFileURL` は、ファイルがあると `/private` を外すため使わない）
    func workspacePath(for url: URL) -> WorkspacePath? {
        guard url.isFileURL else { return nil }
        let root = rootPath.split(separator: "/").map(String.init)
        var components: [String] = []
        for component in url.path(percentEncoded: false).split(separator: "/") {
            switch component {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(String(component))
            }
        }
        guard components.count >= root.count, zip(components, root).allSatisfy({ $0 == $1 }) else { return nil }
        return WorkspacePath(components: Array(components.dropFirst(root.count)))
    }
}

/// ツリーのペーストボードとドラッグの中身（T15。仕様 FT-02、設計書 2.5）
enum FileTreePasteboard {
    /// ツリー内のドラッグの型（アプリ専用。値は項目の相対パス）。ドロップはこの型だけを受ける（Finder などからの
    /// ファイル URL だけのドラッグと区別する。FT-08 の取り込みは P1）
    static let treeItemType = NSPasteboard.PasteboardType((Bundle.main.bundleIdentifier ?? "MiketaReviewer") + ".file-tree-item")

    /// ツリーのドラッグの元のワークスペースのルート（アプリ専用。値は絶対パス）。ほかのウィンドウのツリーからの
    /// ドラッグを見分ける（対話パネルの入力欄。T66）
    static let treeRootType = NSPasteboard.PasteboardType((Bundle.main.bundleIdentifier ?? "MiketaReviewer") + ".file-tree-root")

    /// ドラッグの 1 行分。アプリ専用の型（相対パスとルート）と、ツリーの外へ出すためのファイル URL を載せる
    static func draggingItem(for path: WorkspacePath, url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(path.description, forType: treeItemType)
        var root = url
        for _ in path.components {
            root.deleteLastPathComponent()
        }
        item.setString(root.path(percentEncoded: false), forType: treeRootType)
        item.setString(url.absoluteString, forType: .fileURL)
        return item
    }

    /// ドラッグの中身の項目と、元のワークスペースのルート（ドラッグした順）。アプリ専用の型のない項目は除く
    static func draggedItems(in pasteboard: NSPasteboard) -> [(path: WorkspacePath, rootPath: String?)] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.string(forType: treeItemType).flatMap { WorkspacePath($0) }.map { ($0, item.string(forType: treeRootType)) }
        }
    }

    /// ドラッグの中身の項目（ドラッグした順）。アプリ専用の型のない項目は除く
    static func draggedPaths(in pasteboard: NSPasteboard) -> [WorkspacePath] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.string(forType: treeItemType).flatMap { WorkspacePath($0) }
        }
    }

    /// コピー（⌘C）。ファイル URL を書く（`public.file-url`。Finder とやり取りできる標準の型）
    static func writeFileURLs(_ urls: [URL], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map { $0 as NSURL })
    }

    /// ペーストボードのファイル URL（書かれた順）
    static func fileURLs(in pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects ?? []).compactMap { $0 as? URL }
    }

    /// ペースト（⌘V）で受け付ける項目。ファイル URL が 1 つ以上あり、すべてがこのワークスペースの中（ルートを除く）のときだけ。
    /// 1 つでも外のもの（Finder でコピーしたワークスペースの外のファイルなど）があれば nil（取り込みの FT-08 は P1。暫定）
    static func workspacePaths(in pasteboard: NSPasteboard, locator: WorkspaceFileLocator) -> [WorkspacePath]? {
        let urls = fileURLs(in: pasteboard)
        guard !urls.isEmpty else { return nil }
        var paths: [WorkspacePath] = []
        for url in urls {
            guard let path = locator.workspacePath(for: url), !path.isRoot else { return nil }
            paths.append(path)
        }
        return paths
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
