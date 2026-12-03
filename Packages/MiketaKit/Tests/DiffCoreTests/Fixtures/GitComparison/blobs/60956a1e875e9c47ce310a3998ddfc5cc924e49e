import AppKit
import XCTest

/// 保存と閉じる（ED-01、ED-09、NFR-05。設計書 2.2、2.3）。
///
/// 確認のボタンはアプリの `UnsavedChangesAlert.ButtonIdentifier` の識別子で探す。メニューを名前で探すので、英語で起動する。
final class SaveAndCloseUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `EditorTabBarView.accessibilityIdentifierValue`
    private static let tabBarIdentifier = "editor-tab-bar"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"
    /// アプリの `UnsavedChangesAlert.ButtonIdentifier.cancel`
    private static let cancelButtonIdentifier = "unsaved-changes-cancel"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func makeApplication(_ launch: UITestLaunch) -> XCUIApplication {
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        return app
    }

    @MainActor
    private func fileURL(_ relative: String, in launch: UITestLaunch) -> URL {
        launch.workspaceFolder.appending(path: relative, directoryHint: .notDirectory)
    }

    /// 起動して、ワークスペースのウィンドウを返す
    @MainActor
    private func launchWindow(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.outlines[Self.outlineIdentifier].waitForExistence(timeout: 5))
        return window
    }

    /// ツリーの行をダブルクリックして固定のタブで開き、エディタに内容が出るまで待つ
    @MainActor
    private func openInTab(_ path: String, expecting contents: String, in window: XCUIElement) -> XCUIElement {
        let row = window.outlines[Self.outlineIdentifier].descendants(matching: .any).matching(identifier: path).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.doubleClick()
        XCTAssertTrue(tab(path, in: window).waitForExistence(timeout: 5))
        let editor = window.textViews.matching(identifier: Self.textViewIdentifier).firstMatch
        XCTAssertTrue(waitForValue(of: editor, toBe: contents))
        return editor
    }

    @MainActor
    private func tab(_ path: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: Self.tabBarIdentifier).firstMatch
            .descendants(matching: .any).matching(identifier: "editor-tab:\(path)").firstMatch
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe expected: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// `condition` が真になるまで待つ
    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 編集して ⌘S を押すと、ディスクの内容が変わる（ED-01）
    @MainActor
    func testCommandSSavesTheEditToDisk() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        let editor = openInTab("a.txt", expecting: "alpha", in: window)

        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText("!")
        XCTAssertTrue(waitForValue(of: editor, toBe: "alpha!"))
        app.typeKey("s", modifierFlags: .command)

        let url = fileURL("a.txt", in: launch)
        XCTAssertTrue(waitUntil { (try? String(contentsOf: url, encoding: .utf8)) == "alpha!" })
    }

    /// 未保存のまま ⌘W を押すと確認が出て、キャンセルするとタブは閉じず、変更も残る（ED-09、NFR-05）
    @MainActor
    func testCommandWOnUnsavedTabAsksAndCancelKeepsIt() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        let editor = openInTab("a.txt", expecting: "alpha", in: window)

        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText("!")
        XCTAssertTrue(waitForValue(of: editor, toBe: "alpha!"))
        app.typeKey("w", modifierFlags: .command)

        let cancel = window.sheets.buttons.matching(identifier: Self.cancelButtonIdentifier).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()

        XCTAssertTrue(waitUntil { !window.sheets.firstMatch.exists })
        XCTAssertTrue(tab("a.txt", in: window).exists)
        XCTAssertTrue(waitForValue(of: editor, toBe: "alpha!"))
        XCTAssertEqual(try String(contentsOf: fileURL("a.txt", in: launch), encoding: .utf8), "alpha")
    }

    /// タブがないときの ⌘W で、ウィンドウが閉じる（ED-01）
    @MainActor
    func testCommandWWithoutTabsClosesTheWindow() throws {
        let launch = try UITestLaunch(for: self)
        let app = makeApplication(launch)
        let window = launchWindow(app)

        app.typeKey("w", modifierFlags: .command)

        XCTAssertTrue(waitUntil { !window.exists })
    }
}
