import XCTest

/// フォルダを開く（WS-01、WS-02、WS-03）。
final class MiketaReviewerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 起動引数でフォルダを開くと、タイトルがフォルダ名のウィンドウが 1 つ出る。
    @MainActor
    func testOpeningFolderShowsOneWindowTitledWithFolderName() throws {
        let launch = try UITestLaunch(for: self)
        let app = launch.makeApplication()
        app.launch()

        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertEqual(window.title, launch.workspaceFolderName)
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).count, 1)
    }

    /// 同じフォルダをもう一度開いても（末尾のスラッシュの有無が違う書き方でも）、ウィンドウは 1 つのまま。
    @MainActor
    func testOpeningSameFolderAgainKeepsOneWindow() throws {
        let launch = try UITestLaunch(for: self)
        let path = launch.workspaceFolder.path(percentEncoded: false)
        let withoutSlash = path.hasSuffix("/") ? String(path.dropLast()) : path
        let app = launch.makeApplication(opening: [withoutSlash, withoutSlash + "/", withoutSlash])
        app.launch()

        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertEqual(window.title, launch.workspaceFolderName)
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).count, 1)
    }
}
