import XCTest

/// ワークスペースのウィンドウの構成（仕様 3.1、NFR-08）。
final class WorkspaceLayoutUITests: XCTestCase {
    /// アプリの `NavigatorViewController.accessibilityIdentifier`
    private static let navigatorIdentifier = "workspace-navigator"
    /// アプリの `EditorAreaViewController.accessibilityIdentifier`
    private static let editorAreaIdentifier = "workspace-editor-area"
    /// アプリの `EditorAreaViewController.emptyStateAccessibilityIdentifier`
    private static let editorAreaEmptyStateIdentifier = "editor-area-empty-state"
    /// アプリの `WorkspaceToolbar.toggleSidebarAccessibilityIdentifier`
    private static let toggleSidebarIdentifier = "toolbar-toggle-sidebar"
    /// アプリの `WorkspaceToolbar.toggleInspectorAccessibilityIdentifier`
    private static let toggleInspectorIdentifier = "toolbar-toggle-inspector"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// フォルダを開いたウィンドウ。メニューを名前で探すので、英語で起動する。
    @MainActor
    private func launchWorkspaceWindow() throws -> (app: XCUIApplication, window: XCUIElement) {
        let launch = try UITestLaunch(for: self)
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return (app, window)
    }

    /// 表示メニューの項目でサイドバーを隠して、また表示できる。項目の名前は状態に合わせて変わる。
    @MainActor
    func testSidebarTogglesFromViewMenu() throws {
        let (app, window) = try launchWorkspaceWindow()
        let navigator = window.groups.element(identifiedBy: Self.navigatorIdentifier)
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))
        let viewMenu = app.menuBars.menuBarItems["View"]

        viewMenu.click()
        app.menuItems["Hide Sidebar"].click()
        XCTAssertTrue(navigator.waitForNonExistence(timeout: 5))

        viewMenu.click()
        app.menuItems["Show Sidebar"].click()
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))
    }

    /// ツールバーのボタンでサイドバーを隠して、また表示できる。
    @MainActor
    func testSidebarTogglesFromToolbar() throws {
        let (_, window) = try launchWorkspaceWindow()
        let navigator = window.groups.element(identifiedBy: Self.navigatorIdentifier)
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))
        let toggle = window.buttons.element(identifiedBy: Self.toggleSidebarIdentifier)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))

        toggle.click()
        XCTAssertTrue(navigator.waitForNonExistence(timeout: 5))

        toggle.click()
        XCTAssertTrue(navigator.waitForExistence(timeout: 5))
    }

    /// 開いたばかりのウィンドウでは、中央の領域にファイルが開かれていないことの表示が出る。
    /// インスペクタの中身はフェーズ 3 なので、インスペクタの切り替えは出さない。
    @MainActor
    func testNewWindowShowsEmptyEditorAreaWithoutInspector() throws {
        let (app, window) = try launchWorkspaceWindow()

        XCTAssertTrue(window.groups.element(identifiedBy: Self.editorAreaIdentifier).waitForExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts.element(identifiedBy: Self.editorAreaEmptyStateIdentifier).exists)
        XCTAssertFalse(window.buttons.element(identifiedBy: Self.toggleInspectorIdentifier).exists)

        app.menuBars.menuBarItems["View"].click()
        XCTAssertFalse(app.menuItems["Show Inspector"].exists)
        XCTAssertFalse(app.menuItems["Hide Inspector"].exists)
        app.typeKey(.escape, modifierFlags: [])
    }
}
