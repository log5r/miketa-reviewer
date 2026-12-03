import AppKit
import XCTest

/// エディタのタブ（ED-01、ED-06、ED-10、WS-05。設計書 2.3、7.2、8.1）。
///
/// タブバーはアプリが役割 `tabGroup`（識別子 `editor-tab-bar`）、タブは役割 `radioButton`（識別子 `editor-tab:<相対パス>`、
/// 値は選択中なら 1）にしている。XCUITest は `tabGroup` の中の `radioButton` を種類 `.tab` として返し、値は数の 1 と 0 になる。
/// テキストビューの識別子は `code-text-view`。メニューを名前で探すので、英語で起動する。
final class EditorTabsUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `EditorTabBarView.accessibilityIdentifierValue`
    private static let tabBarIdentifier = "editor-tab-bar"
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

    /// 開くためのフォルダに `contents` のファイルを作る
    @MainActor
    private func createFile(_ relative: String, _ contents: Data, in launch: UITestLaunch) throws {
        let url = launch.workspaceFolder.appending(path: relative, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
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

    /// ツリーの相対パスの行
    @MainActor
    private func row(_ path: String, in window: XCUIElement) -> XCUIElement {
        let row = window.outlines[Self.outlineIdentifier].descendants(matching: .any).matching(identifier: path).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        return row
    }

    @MainActor
    private func tabBar(in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: Self.tabBarIdentifier).firstMatch
    }

    @MainActor
    private func tab(_ path: String, in window: XCUIElement) -> XCUIElement {
        tabBar(in: window).descendants(matching: .any).matching(identifier: "editor-tab:\(path)").firstMatch
    }

    /// タブの数（XCUITest は `tabGroup` の中の `radioButton` を `.tab` として返す）
    @MainActor
    private func tabCount(in window: XCUIElement) -> Int {
        tabBar(in: window).tabs.count
    }

    /// タブが選択中になるまで待つ（値は数の 1）
    @MainActor
    private func waitUntilSelected(_ tab: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 1"), object: tab)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 選択中のタブのテキストビュー（選択中でないタブのビューは階層に入らない）
    @MainActor
    private func textView(in window: XCUIElement) -> XCUIElement {
        window.textViews.matching(identifier: Self.textViewIdentifier).firstMatch
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe expected: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func quit(_ app: XCUIApplication) {
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
    }

    /// シングルクリックで開くと、プレビュータブが 1 つのまま中身だけが変わる（ED-10）。
    @MainActor
    func testSingleClicksKeepOnePreviewTab() throws {
        let launch = try UITestLaunch(for: self)
        try createFile("a.txt", Data("alpha".utf8), in: launch)
        try createFile("b.txt", Data("beta".utf8), in: launch)
        let app = makeApplication(launch)
        let window = launchWindow(app)

        row("a.txt", in: window).click()
        XCTAssertTrue(tab("a.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(of: textView(in: window), toBe: "alpha"))

        row("b.txt", in: window).click()
        XCTAssertTrue(tab("b.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(of: textView(in: window), toBe: "beta"))
        XCTAssertFalse(tab("a.txt", in: window).exists)
        XCTAssertEqual(tabCount(in: window), 1)
    }

    /// ダブルクリックで開いたタブは固定になり、次のシングルクリックは別のタブで開く（ED-10）。
    @MainActor
    func testDoubleClickPinsSoTheNextClickOpensAnotherTab() throws {
        let launch = try UITestLaunch(for: self)
        try createFile("a.txt", Data("alpha".utf8), in: launch)
        try createFile("b.txt", Data("beta".utf8), in: launch)
        let app = makeApplication(launch)
        let window = launchWindow(app)

        row("a.txt", in: window).doubleClick()
        XCTAssertTrue(tab("a.txt", in: window).waitForExistence(timeout: 5))

        row("b.txt", in: window).click()
        XCTAssertTrue(tab("b.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(tab("a.txt", in: window).exists)
        XCTAssertEqual(tabCount(in: window), 2)
        XCTAssertTrue(waitForValue(of: textView(in: window), toBe: "beta"))
    }

    /// 終了して再起動すると、タブ、選択中のタブ、カーソルの位置が戻る（WS-05）。
    /// カーソルは ⌘↓（エディタでは文末へ移動。メインメニューのキー等価にはない）で文末に置き、戻った位置に文字を打って確かめる。
    @MainActor
    func testTabsSelectionAndCursorAreRestoredAfterRelaunch() throws {
        let launch = try UITestLaunch(for: self)
        try createFile("a.txt", Data("alpha".utf8), in: launch)
        try createFile("b.txt", Data("first\nsecond".utf8), in: launch)
        let app = makeApplication(launch)
        var window = launchWindow(app)

        row("a.txt", in: window).doubleClick()
        XCTAssertTrue(tab("a.txt", in: window).waitForExistence(timeout: 5))
        row("b.txt", in: window).doubleClick()
        XCTAssertTrue(tab("b.txt", in: window).waitForExistence(timeout: 5))
        let editor = textView(in: window)
        XCTAssertTrue(waitForValue(of: editor, toBe: "first\nsecond"))
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        // ⌘↓ はタブを開かない（タブは 2 つのまま）
        XCTAssertEqual(tabCount(in: window), 2)
        tab("a.txt", in: window).click()
        XCTAssertTrue(waitUntilSelected(tab("a.txt", in: window)))
        quit(app)

        let saved = try String(contentsOf: try XCTUnwrap(launch.savedWindowStateFiles.first), encoding: .utf8)
        XCTAssertTrue(saved.contains("\"selectedPath\" : \"a.txt\""), saved)
        XCTAssertTrue(saved.contains("\"location\" : 12"), saved)

        window = launchWindow(app)
        XCTAssertTrue(tab("a.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(tab("b.txt", in: window).exists)
        XCTAssertTrue(waitUntilSelected(tab("a.txt", in: window)))
        XCTAssertTrue(waitForValue(of: textView(in: window), toBe: "alpha"))

        // 選び直したタブでは、保存したカーソルの位置（文末）に打てる。
        // タブのクリックではフォーカスはツリーに残る（復元でもエディタへ移さない。計画 8.3 の G24）。テキストのクリックは
        // カーソルを動かすので、キーボード（⇥ で次のキービュー）でエディタへ移してから打つ
        tab("b.txt", in: window).click()
        let restored = textView(in: window)
        XCTAssertTrue(waitForValue(of: restored, toBe: "first\nsecond"))
        app.typeKey(.tab, modifierFlags: [])
        app.typeText("!")
        XCTAssertTrue(waitForValue(of: restored, toBe: "first\nsecond!"))
    }

    /// バイナリファイルはエディタで開かず、案内を出す（ED-06）。
    @MainActor
    func testBinaryFileShowsNoticeInsteadOfEditor() throws {
        let launch = try UITestLaunch(for: self)
        try createFile("image.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D]), in: launch)
        let app = makeApplication(launch)
        let window = launchWindow(app)

        row("image.png", in: window).click()

        XCTAssertTrue(tab("image.png", in: window).waitForExistence(timeout: 5))
        let notice = window.descendants(matching: .any).matching(identifier: "binary-file-notice").firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertTrue(window.buttons["Quick Look"].exists)
        XCTAssertTrue(window.buttons["Open with Default App"].exists)
        XCTAssertFalse(textView(in: window).exists)
    }
}
