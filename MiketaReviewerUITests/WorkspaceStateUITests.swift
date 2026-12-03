import XCTest

/// ワークスペースの状態の保存と復元（WS-05、NFR-08。設計書 2.2、10.2）。
///
/// AppKit の復元の保存先は差し替えられないので、`-ApplePersistenceIgnoreState YES` で起動して AppKit の復元は使わない。
/// 再起動では起動引数で同じフォルダを開き、レイアウトが `-MiketaStateDirectory` の状態ファイルから戻ることを確かめる。
/// AppKit の復元そのもの（フォルダを指定しない再起動でウィンドウが戻る）は手で確かめる。
final class WorkspaceStateUITests: XCTestCase {
    /// アプリの `NavigatorViewController.accessibilityIdentifier`
    private static let navigatorIdentifier = "workspace-navigator"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// フォルダを開いて起動する。メニューを名前で探すので、英語で起動する。
    @MainActor
    private func launch(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return window
    }

    /// ⌘Q で終了し（終了の流れで状態が保存される）、終わるまで待つ。
    @MainActor
    private func quit(_ app: XCUIApplication) {
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
    }

    /// サイドバーを隠して終了し、再起動すると、同じフォルダのウィンドウがサイドバーを隠したまま開く。
    @MainActor
    func testHiddenSidebarStaysHiddenAfterRelaunch() throws {
        let launch = try UITestLaunch(for: self)
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        var window = self.launch(app)
        let navigator = window.groups.element(identifiedBy: Self.navigatorIdentifier)
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))

        app.menuBars.menuBarItems["View"].click()
        app.menuItems["Hide Sidebar"].click()
        XCTAssertTrue(navigator.waitForNonExistence(timeout: 5))
        quit(app)
        XCTAssertEqual(launch.savedWindowStateFiles.count, 1, "The layout should be saved in the state directory given by the launch argument")

        window = self.launch(app)
        XCTAssertEqual(window.title, launch.workspaceFolderName)
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).count, 1)
        XCTAssertFalse(window.groups.element(identifiedBy: Self.navigatorIdentifier).waitForExistence(timeout: 2))

        // 表示し直せる（隠す前の幅に戻る）
        app.menuBars.menuBarItems["View"].click()
        app.menuItems["Show Sidebar"].click()
        XCTAssertTrue(window.groups.element(identifiedBy: Self.navigatorIdentifier).waitForExistence(timeout: 5))
    }

    /// 分割の幅を変えて終了し、再起動すると同じ幅で開く。
    @MainActor
    func testSidebarWidthIsRestoredAfterRelaunch() throws {
        let launch = try UITestLaunch(for: self)
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        var window = self.launch(app)
        let navigator = window.groups.element(identifiedBy: Self.navigatorIdentifier)
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))
        let originalWidth = navigator.frame.width

        let splitter = window.splitters.firstMatch
        XCTAssertTrue(splitter.waitForExistence(timeout: 5))
        let start = splitter.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // macOS では press(forDuration:thenDragTo:) はドラッグにならない（分割の線もタイトルバーも動かなかった）。押したまま動かすのは click の方
        start.click(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 120, dy: 0)))
        let changedWidth = navigator.frame.width
        XCTAssertGreaterThan(abs(changedWidth - originalWidth), 40, "Dragging the divider should change the sidebar width")
        quit(app)

        window = self.launch(app)
        let restored = window.groups.element(identifiedBy: Self.navigatorIdentifier)
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertEqual(restored.frame.width, changedWidth, accuracy: 2)
    }
}
