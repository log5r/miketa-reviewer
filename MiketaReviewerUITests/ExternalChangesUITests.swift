import AppKit
import XCTest

/// 外部変更の反映と非アクティブ時の自動保存（ED-04、ED-08、FT-04。設計書 2.2、2.3、8.1）。
///
/// ディスクの書き換えと削除はテストのランナーが一時ディレクトリの中で行い、アプリはワークスペースの監視で気づく。
/// バナーはアプリの `EditorBannerKind.accessibilityIdentifier` の識別子で探す。ラベルを英語で比べるので、英語で起動する。
final class ExternalChangesUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `EditorTabBarView.accessibilityIdentifierValue`
    private static let tabBarIdentifier = "editor-tab-bar"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"
    /// アプリの `EditorBannerKind.diskConflict.accessibilityIdentifier`
    private static let conflictBannerIdentifier = "disk-conflict-banner"
    /// アプリの `EditorBannerKind.missingOnDisk.accessibilityIdentifier`
    private static let missingBannerIdentifier = "missing-file-banner"
    /// アプリの `EditorTabBarView.diskComparisonTabAccessibilityIdentifierPrefix`
    private static let diskComparisonTabPrefix = "editor-disk-comparison-tab:"
    /// アプリの `DiffViewController.tableAccessibilityIdentifier`
    private static let diffTableIdentifier = "diff-table"
    /// 監視の変化が届くまでの待ち（FSEvents の遅れとまとめの間隔を含む）
    private static let watchTimeout: TimeInterval = 10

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
        XCTAssertTrue(window.outlines.element(identifiedBy: Self.outlineIdentifier).waitForExistence(timeout: 5))
        return window
    }

    /// ツリーの行をダブルクリックして固定のタブで開き、エディタに内容が出るまで待つ
    @MainActor
    private func openInTab(_ path: String, expecting contents: String, in window: XCUIElement) -> XCUIElement {
        let row = window.outlines.element(identifiedBy: Self.outlineIdentifier).descendant(identifiedBy: path)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.doubleClick()
        XCTAssertTrue(tab(path, in: window).waitForExistence(timeout: 5))
        let editor = window.textViews.element(identifiedBy: Self.textViewIdentifier)
        XCTAssertTrue(waitForValue(of: editor, toBe: contents))
        return editor
    }

    @MainActor
    private func tab(_ path: String, in window: XCUIElement) -> XCUIElement {
        window.descendant(identifiedBy: Self.tabBarIdentifier)
            .descendant(identifiedBy: "editor-tab:\(path)")
    }

    @MainActor
    private func banner(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        window.descendant(identifiedBy: identifier)
    }

    /// 末尾に `text` を打ち、エディタに出るまで待つ
    @MainActor
    private func append(_ text: String, to editor: XCUIElement, expecting expected: String, in app: XCUIApplication) {
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText(text)
        XCTAssertTrue(waitForValue(of: editor, toBe: expected))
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

    /// 開いている未編集のファイルを外で書き換えると、エディタの内容が変わる（FT-04）
    @MainActor
    func testExternalRewriteUpdatesTheEditor() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        let editor = openInTab("a.txt", expecting: "alpha", in: window)

        try Data("beta".utf8).write(to: fileURL("a.txt", in: launch))

        XCTAssertTrue(waitForValue(of: editor, toBe: "beta", timeout: Self.watchTimeout))
        XCTAssertFalse(banner(Self.conflictBannerIdentifier, in: window).exists)
    }

    /// 編集中に外で書き換えると、衝突のバナーが出る。エディタの内容は自分の変更のまま（ED-04）
    @MainActor
    func testExternalRewriteWhileEditingShowsTheConflictBanner() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        let editor = openInTab("a.txt", expecting: "alpha", in: window)
        append("!", to: editor, expecting: "alpha!", in: app)

        try Data("beta".utf8).write(to: fileURL("a.txt", in: launch))

        let conflict = banner(Self.conflictBannerIdentifier, in: window)
        XCTAssertTrue(conflict.waitForExistence(timeout: Self.watchTimeout))
        XCTAssertTrue(conflict.buttons["Keep My Changes"].exists)
        XCTAssertTrue(conflict.buttons["Load Disk Version"].exists)
        XCTAssertTrue(waitForValue(of: editor, toBe: "alpha!"))
        XCTAssertEqual(try String(contentsOf: fileURL("a.txt", in: launch), encoding: .utf8), "beta")
    }

    /// 衝突のバナーの「比較する」で、ディスクの内容とエディタの内容の差分が、ディスクとの比較のタブで開く（ED-04、DF-19。T51）。
    /// 比べるだけで、衝突は解かず、ディスクも書き換えない
    @MainActor
    func testCompareFromTheConflictBannerOpensTheDiff() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        let editor = openInTab("a.txt", expecting: "alpha", in: window)
        append("!", to: editor, expecting: "alpha!", in: app)
        try Data("beta".utf8).write(to: fileURL("a.txt", in: launch))
        let conflict = banner(Self.conflictBannerIdentifier, in: window)
        XCTAssertTrue(conflict.waitForExistence(timeout: Self.watchTimeout))

        conflict.buttons["Compare"].click()

        let comparisonTab = window.descendant(identifiedBy: Self.tabBarIdentifier)
            .descendant(identifiedBy: Self.diskComparisonTabPrefix + "a.txt")
        XCTAssertTrue(comparisonTab.waitForExistence(timeout: 5))
        XCTAssertEqual(comparisonTab.label, "a.txt, Disk Comparison")
        let table = window.tables.element(identifiedBy: Self.diffTableIdentifier)
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        // 旧側（ディスク）と新側（エディタ）の行が両方出る
        for text in ["beta", "alpha!"] {
            let row = table.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), "\(text) の行が出ない")
        }
        XCTAssertEqual(try String(contentsOf: fileURL("a.txt", in: launch), encoding: .utf8), "beta")
    }

    /// 開いているファイルを外で削除すると、タブは残り、ディスク上にないことがタブとバナーに出る（ED-04）
    @MainActor
    func testDeletingTheOpenFileMarksTheTab() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        _ = openInTab("a.txt", expecting: "alpha", in: window)

        try FileManager.default.removeItem(at: fileURL("a.txt", in: launch))

        XCTAssertTrue(banner(Self.missingBannerIdentifier, in: window).waitForExistence(timeout: Self.watchTimeout))
        let tab = tab("a.txt", in: window)
        XCTAssertTrue(tab.exists)
        XCTAssertTrue(waitUntil { tab.label == "a.txt, Not on Disk" })
    }

    /// 別のアプリに切り替えると、未保存の変更が保存される（ED-08）。
    ///
    /// 切り替える先は Finder（常に動いている）。前面に出すだけで、Finder の中では何も操作しない
    @MainActor
    func testSwitchingToAnotherAppSaves() throws {
        let launch = try UITestLaunch(for: self)
        try Data("alpha".utf8).write(to: fileURL("a.txt", in: launch))
        let app = makeApplication(launch)
        let window = launchWindow(app)
        let editor = openInTab("a.txt", expecting: "alpha", in: window)
        append("!", to: editor, expecting: "alpha!", in: app)
        let url = fileURL("a.txt", in: launch)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "alpha")

        XCUIApplication(bundleIdentifier: "com.apple.finder").activate()

        XCTAssertTrue(waitUntil { (try? String(contentsOf: url, encoding: .utf8)) == "alpha!" })
        app.activate()
    }
}
