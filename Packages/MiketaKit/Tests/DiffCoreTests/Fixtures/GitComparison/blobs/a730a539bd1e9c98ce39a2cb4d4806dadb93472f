import Foundation
import XCTest

/// UI テストの共通の手助け（設計書 10.2）。
///
/// テストごとに一時ディレクトリを作り、その中に開くためのフォルダと UserDefaults の保存先を置く。
/// アプリは DEBUG ビルドでだけ受け付ける起動引数で、そのフォルダを開き、ユーザーの状態の代わりにそこを使う。
/// 前回のウィンドウの状態は `-ApplePersistenceIgnoreState YES` で読まない。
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
    /// `makeApplication` で作ったアプリ。テストの終わりに終了する
    private var application: XCUIApplication?

    /// ワークスペースのウィンドウの識別子（アプリの `WorkspaceWindowController.windowAccessibilityIdentifier`）
    static let workspaceWindowIdentifier = "workspace-window"

    /// 一時ディレクトリと開くためのフォルダを作り、`testCase` の終わりに片付ける。
    init(for testCase: XCTestCase) throws {
        let unique = UUID().uuidString.prefix(8)
        rootDirectory = FileManager.default.temporaryDirectory
            .appending(path: "MiketaReviewerUITests-\(unique)", directoryHint: .isDirectory)
        workspaceFolder = rootDirectory.appending(path: "Workspace-\(unique)", directoryHint: .isDirectory)
        userDefaultsFile = rootDirectory.appending(path: "UserDefaults.plist", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: workspaceFolder, withIntermediateDirectories: true)

        testCase.addTeardownBlock { @MainActor [self] in
            application?.terminate()
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    /// フォルダの名前（ウィンドウのタイトルになる）
    var workspaceFolderName: String {
        workspaceFolder.lastPathComponent
    }

    /// 起動引数を設定したアプリ。`folders` を指定した順に開く（既定は `workspaceFolder` を 1 回）。
    func makeApplication(opening folders: [String]? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        var arguments = [
            "-ApplePersistenceIgnoreState", "YES",
            "-MiketaUserDefaultsPath", userDefaultsFile.path(percentEncoded: false),
        ]
        for folder in folders ?? [workspaceFolder.path(percentEncoded: false)] {
            arguments += ["-MiketaOpenFolder", folder]
        }
        app.launchArguments = arguments
        application = app
        return app
    }

    /// ワークスペースのウィンドウ
    static func workspaceWindows(of app: XCUIApplication) -> XCUIElementQuery {
        app.windows.matching(identifier: workspaceWindowIdentifier)
    }
}
