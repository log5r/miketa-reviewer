import XCTest

/// プロジェクトの骨組みの配線を確かめる UI テスト。アプリが起動してウィンドウを出すことだけを確かめる。
final class MiketaReviewerUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunchShowsWindow() throws {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
    }
}
