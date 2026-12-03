import AppKit
import Foundation
import XCTest

/// UI テストの共通の手助け（設計書 10.2）。
///
/// テストごとに一時ディレクトリを作り、その中に開くためのフォルダ、UserDefaults の保存先、状態の保存先、
/// 最近のフォルダの一覧のファイルを置く。アプリは DEBUG ビルドでだけ受け付ける起動引数で、そのフォルダを開き、
/// ユーザーの状態の代わりにそこを使う（最近のフォルダもユーザーの最近使った項目に記録しない）。
/// 前回のウィンドウの状態は `-ApplePersistenceIgnoreState YES` で読まない（AppKit は既存の状態に触れず、
/// 新しい状態を一時的な場所に書く。設計書 10.2）。
/// ログインシェルは `-MiketaResolveShellEnvironment NO` で実行しない。
/// パスのコピーなどは `-MiketaPasteboardName` でテストごとのペーストボードに書かせ、ユーザーのクリップボードに触れない。
/// 信頼確認（WS-07）で止まらないよう、既定で `-MiketaTrustWorkspaces YES` を付ける。信頼確認を確かめるテストだけが外す。
/// テストの終わりに、アプリを終了して一時ディレクトリを消す。
///
/// 一時ディレクトリは UI テストのランナーの一時ディレクトリに作る。ランナーはサンドボックスの中で動くので、
/// ランナーが書き込めるのはそこだけである。
@MainActor
final class UITestLaunch {
    /// このテストの一時ディレクトリ
    let rootDirectory: URL
    /// 開くためのフォルダ。名前はテストごとに変わる
    let workspaceFolder: URL
    /// アプリの UserDefaults の保存先
    let userDefaultsFile: URL
    /// アプリの状態の保存先のルート（Application Support の代わり。設計書 7.1、10.2）
    let stateDirectory: URL
    /// 最近のフォルダの一覧のファイル（ユーザーの最近使った項目の代わり。設計書 2.2、10.2）
    let recentFoldersFile: URL
    /// アプリがパスのコピーなどで書くペーストボードの名前（ユーザーのクリップボードの代わり。設計書 10.2）
    let pasteboardName: String
    /// `makeApplication` で作ったアプリ。テストの終わりに終了する
    private var application: XCUIApplication?

    /// ワークスペースのウィンドウの識別子（アプリの `WorkspaceWindowController.windowAccessibilityIdentifier`）
    static let workspaceWindowIdentifier = "workspace-window"
    /// ウェルカムウィンドウの識別子（アプリの `WelcomeWindowController.windowIdentifier`）
    static let welcomeWindowIdentifier = "welcome-window"

    /// 一時ディレクトリと開くためのフォルダを作り、`testCase` の終わりに片付ける。
    init(for testCase: XCTestCase) throws {
        let unique = UUID().uuidString.prefix(8)
        rootDirectory = FileManager.default.temporaryDirectory
            .appending(path: "MiketaReviewerUITests-\(unique)", directoryHint: .isDirectory)
        workspaceFolder = rootDirectory.appending(path: "Workspace-\(unique)", directoryHint: .isDirectory)
        userDefaultsFile = rootDirectory.appending(path: "UserDefaults.plist", directoryHint: .notDirectory)
        stateDirectory = rootDirectory.appending(path: "State", directoryHint: .isDirectory)
        recentFoldersFile = rootDirectory.appending(path: "recent-folders.json", directoryHint: .notDirectory)
        pasteboardName = "MiketaReviewerUITests-\(unique)"
        try FileManager.default.createDirectory(at: workspaceFolder, withIntermediateDirectories: true)

        testCase.addTeardownBlock { @MainActor [self] in
            application?.terminate()
            NSPasteboard(name: NSPasteboard.Name(pasteboardName)).releaseGlobally()
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    /// フォルダの名前（ウィンドウのタイトルになる）
    var workspaceFolderName: String {
        workspaceFolder.lastPathComponent
    }

    /// 起動引数を設定したアプリ。`folders` を指定した順に開く（既定は `workspaceFolder` を 1 回。空なら何も開かない）。
    ///
    /// - Parameter trustingWorkspaces: 真（既定）なら、開くフォルダをすべて信頼済みとして扱い、信頼確認を出さない。
    ///   偽なら、通常の起動と同じく記録を読み、記録がなければ確認を出す（記録は `stateDirectory` の `trust.json`）
    func makeApplication(opening folders: [String]? = nil, trustingWorkspaces: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        var arguments = [
            "-ApplePersistenceIgnoreState", "YES",
            "-MiketaUserDefaultsPath", userDefaultsFile.path(percentEncoded: false),
            "-MiketaStateDirectory", stateDirectory.path(percentEncoded: false),
            // ユーザーのログインシェルと rc を実行しない
            "-MiketaResolveShellEnvironment", "NO",
            // ユーザーの最近使った項目に記録しない（設計書 10.2）
            "-MiketaRecentFoldersFile", recentFoldersFile.path(percentEncoded: false),
            "-MiketaPasteboardName", pasteboardName,
        ]
        if trustingWorkspaces {
            arguments += ["-MiketaTrustWorkspaces", "YES"]
        }
        for folder in folders ?? [workspaceFolder.path(percentEncoded: false)] {
            arguments += ["-MiketaOpenFolder", folder]
        }
        app.launchArguments = arguments
        application = app
        return app
    }

    /// 状態の保存先の信頼の記録（設計書 7.3）
    var trustRecordsFile: URL {
        stateDirectory.appending(path: "trust.json", directoryHint: .notDirectory)
    }

    /// 最近のフォルダの一覧を書く（新しい順）。起動する前に呼ぶ
    func writeRecentFolders(_ folders: [URL]) throws {
        let paths = folders.map { $0.path(percentEncoded: false) }
        try JSONEncoder().encode(paths).write(to: recentFoldersFile)
    }

    /// アプリが書いた最近のフォルダの一覧（新しい順）。ファイルがなければ空
    var savedRecentFolderPaths: [String] {
        guard let data = try? Data(contentsOf: recentFoldersFile) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    /// アプリがパスのコピーなどで書くペーストボード
    var pasteboard: NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name(pasteboardName))
    }

    /// `relative`（末尾が `/` ならフォルダ）を開くためのフォルダに作る
    func createItem(_ relative: String) throws {
        if relative.hasSuffix("/") {
            try FileManager.default.createDirectory(
                at: workspaceFolder.appending(path: String(relative.dropLast()), directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
        } else {
            let url = workspaceFolder.appending(path: relative, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("text\n".utf8).write(to: url)
        }
    }

    /// 開くためのフォルダの、シンボリックリンクを解決した絶対パス（アプリのパスのコピーはこれを使う）
    var resolvedWorkspacePath: String {
        let path = workspaceFolder.path(percentEncoded: false)
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 状態の保存先に書かれた `window-state.json`（ワークスペースごと）
    var savedWindowStateFiles: [URL] {
        let workspaces = stateDirectory.appending(path: "workspaces", directoryHint: .isDirectory)
        let directories = (try? FileManager.default.contentsOfDirectory(at: workspaces, includingPropertiesForKeys: nil)) ?? []
        return directories
            .map { $0.appending(path: "window-state.json", directoryHint: .notDirectory) }
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    /// ワークスペースのウィンドウ
    static func workspaceWindows(of app: XCUIApplication) -> XCUIElementQuery {
        app.windows.matching(identifier: workspaceWindowIdentifier)
    }

    /// ウェルカムウィンドウ
    static func welcomeWindow(of app: XCUIApplication) -> XCUIElement {
        app.windows.matching(identifier: welcomeWindowIdentifier).firstMatch
    }
}
