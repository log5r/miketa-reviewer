import AppKit
import XCTest

/// 設定ウィンドウ（SET-01、SET-03。設計書 2.3）。
///
/// 設定ウィンドウの識別子は `settings-window`、ペインはツールバーのボタン（名前は「General」「Editor」）。
/// 折り返しのチェックボックスの識別子は `settings-wrap-lines`。エディタ（スクロールビュー）の識別子は `code-editor` で、
/// 折り返さないときだけ横のスクロールバーを持つ（`hasHorizontalScroller`。長い行があるときに出る）。
/// 名前で探すものがあるので、英語で起動する。設定は `UITestLaunch` の `-MiketaUserDefaultsPath` のファイルに書かれ、
/// 利用者の設定には書かない。
final class SettingsWindowUITests: XCTestCase {
    /// アプリの `SettingsWindowController.windowIdentifier`
    private static let settingsWindowIdentifier = "settings-window"
    /// アプリの `SettingsIdentifier.wrapLines`
    private static let wrapLinesIdentifier = "settings-wrap-lines"
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `CodeEditorView.accessibilityIdentifierValue`
    private static let editorIdentifier = "code-editor"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"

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
    private func launchWindow(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.outlines.element(identifiedBy: Self.outlineIdentifier).waitForExistence(timeout: 5))
        return window
    }

    @MainActor
    private func settingsWindows(of app: XCUIApplication) -> XCUIElementQuery {
        app.windows.matching(exactIdentifier: Self.settingsWindowIdentifier)
    }

    /// ⌘, で設定ウィンドウを開く
    @MainActor
    private func openSettings(_ app: XCUIApplication) -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindows(of: app).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        return settings
    }

    /// ツールバーのペインのボタン
    @MainActor
    private func paneButton(_ name: String, in settings: XCUIElement) -> XCUIElement {
        settings.toolbars.buttons[name]
    }

    @MainActor
    private func waitForTitle(of window: XCUIElement, toBe title: String, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "title == %@", title), object: window)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe value: Int, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %d", value), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 条件が成り立つまで待つ
    @MainActor
    private func wait(timeout: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return true
    }

    /// エディタの横のスクロールバーがあるか（横長の要素で数える）
    @MainActor
    private func hasHorizontalScrollBar(_ editor: XCUIElement) -> Bool {
        editor.scrollBars.allElementsBoundByIndex.contains { $0.exists && $0.frame.width > $0.frame.height }
    }

    /// ⌘, で設定ウィンドウが開く。もう一度押しても 2 つ目は開かない。タイトルは選んだペインの名前で、⌘W で閉じる（SET-01）
    @MainActor
    func testCommandCommaOpensTheSettingsWindow() throws {
        let launch = try UITestLaunch(for: self)
        let app = makeApplication(launch)
        let workspace = launchWindow(app)

        let settings = openSettings(app)
        // 初めて開くときは「一般」
        XCTAssertTrue(waitForTitle(of: settings, toBe: "General"))
        XCTAssertTrue(paneButton("General", in: settings).exists)
        XCTAssertTrue(paneButton("Editor", in: settings).exists)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertEqual(settingsWindows(of: app).count, 1)

        paneButton("Editor", in: settings).click()
        XCTAssertTrue(waitForTitle(of: settings, toBe: "Editor"))
        XCTAssertTrue(settings.checkBoxes.element(identifiedBy: Self.wrapLinesIdentifier).waitForExistence(timeout: 5))

        // ⌘W は設定ウィンドウ（キーウィンドウ）だけを閉じる
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertTrue(workspace.exists)

        // 開き直すと、最後に選んだペインで開く
        let reopened = openSettings(app)
        XCTAssertTrue(waitForTitle(of: reopened, toBe: "Editor"))
    }

    /// 設定の折り返しを変えると、開いているエディタに反映される（SET-03。設計書 8.1）
    @MainActor
    func testWrapLinesSettingReachesTheOpenEditor() throws {
        let launch = try UITestLaunch(for: self)
        let longLine = (1...200).map { "word\($0)" }.joined(separator: " ")
        try Data("\(longLine)\n".utf8).write(to: launch.workspaceFolder.appending(path: "long.txt", directoryHint: .notDirectory))
        let app = makeApplication(launch)
        let window = launchWindow(app)

        let row = window.outlines.element(identifiedBy: Self.outlineIdentifier).descendant(identifiedBy: "long.txt")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let textView = window.textViews.element(identifiedBy: Self.textViewIdentifier)
        XCTAssertTrue(textView.waitForExistence(timeout: 5))
        let editor = window.scrollViews.element(identifiedBy: Self.editorIdentifier)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        // 既定では折り返すので、横のスクロールバーはない
        XCTAssertFalse(hasHorizontalScrollBar(editor))

        let settings = openSettings(app)
        let editorPane = paneButton("Editor", in: settings)
        XCTAssertTrue(editorPane.waitForExistence(timeout: 5))
        editorPane.click()
        let wrapLines = settings.checkBoxes.element(identifiedBy: Self.wrapLinesIdentifier)
        XCTAssertTrue(wrapLines.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(of: wrapLines, toBe: 1))

        wrapLines.click()
        XCTAssertTrue(waitForValue(of: wrapLines, toBe: 0))
        XCTAssertTrue(wait { self.hasHorizontalScrollBar(editor) }, "折り返しを切っても、エディタに横のスクロールバーが出ない")

        wrapLines.click()
        XCTAssertTrue(waitForValue(of: wrapLines, toBe: 1))
        XCTAssertTrue(wait { !self.hasHorizontalScrollBar(editor) }, "折り返しを入れても、エディタの横のスクロールバーが消えない")
    }
}
