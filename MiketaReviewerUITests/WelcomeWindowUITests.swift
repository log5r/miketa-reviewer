import XCTest

/// ウェルカムウィンドウと最近のフォルダ（WS-01、WS-04。設計書 2.2、10.2）。
///
/// 最近のフォルダは `-MiketaRecentFoldersFile` のファイルに読み書きさせ、ユーザーの最近使った項目には触れない。
/// 起動引数でフォルダを開かず（`makeApplication(opening: [])`）、前回のウィンドウの状態も読まない
/// （`-ApplePersistenceIgnoreState YES`）ので、開くものがない起動になる。
final class WelcomeWindowUITests: XCTestCase {
    /// アプリの `WelcomeView.Identifier`
    private enum Identifier {
        static let openFolderButton = "welcome-open-folder"
        static let recentFolderRow = "welcome-recent-folder"
        static let noRecentFolders = "welcome-no-recent-folders"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// ウェルカムウィンドウの、`name` のフォルダの行
    @MainActor
    private func recentFolderRow(named name: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any)
            .matching(exactIdentifier: Identifier.recentFolderRow)
            .matching(NSPredicate(format: "label == %@", name))
            .firstMatch
    }

    /// 開くものがない起動では、ウェルカムウィンドウが出て、ワークスペースのウィンドウは出ない。
    @MainActor
    func testLaunchWithNothingToOpenShowsWelcomeWindow() throws {
        let launch = try UITestLaunch(for: self)
        let app = launch.makeApplication(opening: [])
        app.launch()

        let welcome = UITestLaunch.welcomeWindow(of: app)
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        XCTAssertTrue(welcome.buttons.element(identifiedBy: Identifier.openFolderButton).exists)
        // 最近のフォルダの一覧は空
        XCTAssertTrue(welcome.descendant(identifiedBy: Identifier.noRecentFolders).exists)
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).count, 0)
    }

    /// 最近のフォルダを矢印キーで選び、Return で開ける。開いたフォルダは一覧の先頭に記録される。
    @MainActor
    func testOpeningRecentFolderWithKeyboard() throws {
        let launch = try UITestLaunch(for: self)
        let other = launch.rootDirectory.appending(path: "Other-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        // 新しい順。先頭（Other）が選ばれた状態で出るので、下矢印で 2 つ目（workspaceFolder）を選ぶ
        try launch.writeRecentFolders([other, launch.workspaceFolder])
        let app = launch.makeApplication(opening: [])
        app.launch()

        let welcome = UITestLaunch.welcomeWindow(of: app)
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        let row = recentFolderRow(named: launch.workspaceFolderName, in: welcome)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(recentFolderRow(named: other.lastPathComponent, in: welcome).exists)

        welcome.typeKey(.downArrow, modifierFlags: [])
        welcome.typeKey(.return, modifierFlags: [])

        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertEqual(window.title, launch.workspaceFolderName)
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).count, 1)
        // 開いたフォルダが一覧の先頭に移る（ユーザーの最近使った項目でなく、起動引数のファイルに記録される）
        let saved = launch.savedRecentFolderPaths.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        XCTAssertEqual(saved.first.map { URL(filePath: $0).lastPathComponent }, launch.workspaceFolderName)
    }

    /// 最近のフォルダから開くと、ウェルカムウィンドウは閉じる。
    @MainActor
    func testOpeningFolderClosesWelcomeWindow() throws {
        let launch = try UITestLaunch(for: self)
        try launch.writeRecentFolders([launch.workspaceFolder])
        let app = launch.makeApplication(opening: [])
        app.launch()

        let welcome = UITestLaunch.welcomeWindow(of: app)
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        let row = recentFolderRow(named: launch.workspaceFolderName, in: welcome)
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        row.doubleClick()

        XCTAssertTrue(UITestLaunch.workspaceWindows(of: app).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(welcome.waitForNonExistence(timeout: 5))
    }
}
