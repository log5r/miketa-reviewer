import AppKit
import XCTest

/// ファイルツリー（FT-01、FT-04、FT-05、WS-05。設計書 2.5、7.2）。
///
/// 行はアプリが相対パスを識別子にしている（`NSTableRowView` の accessibilityIdentifier）。行の種類に頼らず、
/// アウトラインの子孫から識別子で探す。メニューを名前で探すので、英語で起動する。
final class FileTreeUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func makeApplication(_ launch: UITestLaunch) -> XCUIApplication {
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        return app
    }

    /// 起動して、ファイルツリーのアウトラインを返す
    @MainActor
    private func launchTree(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let outline = window.outlines[Self.outlineIdentifier]
        XCTAssertTrue(outline.waitForExistence(timeout: 5))
        return outline
    }

    /// 相対パスの行
    @MainActor
    private func row(_ path: String, in outline: XCUIElement) -> XCUIElement {
        outline.descendants(matching: .any).matching(identifier: path).firstMatch
    }

    /// 行を選び、→ キーで展開する（モデルを通して展開し、子を読んでから行が入る）
    @MainActor
    private func expand(_ path: String, in outline: XCUIElement, of app: XCUIApplication) {
        let folder = row(path, in: outline)
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.click()
        app.typeKey(.rightArrow, modifierFlags: [])
    }

    @MainActor
    private func quit(_ app: XCUIApplication) {
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
    }

    /// フォルダを展開すると子の行が出る（FT-01）。
    @MainActor
    func testExpandingFolderShowsChildren() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("Sources/main.swift")
        try launch.createItem("README.md")
        let app = makeApplication(launch)
        let outline = launchTree(app)

        XCTAssertTrue(row("README.md", in: outline).waitForExistence(timeout: 5))
        XCTAssertFalse(row("Sources/main.swift", in: outline).exists)

        expand("Sources", in: outline, of: app)

        XCTAssertTrue(row("Sources/main.swift", in: outline).waitForExistence(timeout: 5))
    }

    /// 外部でファイルを作ると、ツリーに行が増える（FT-04 の監視の経路）。
    @MainActor
    func testExternallyCreatedFileAppears() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("a.txt")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        XCTAssertTrue(row("a.txt", in: outline).waitForExistence(timeout: 5))
        XCTAssertFalse(row("b.txt", in: outline).exists)

        try launch.createItem("b.txt")

        XCTAssertTrue(row("b.txt", in: outline).waitForExistence(timeout: 10))
        XCTAssertTrue(row("a.txt", in: outline).exists)
    }

    /// パスのコピー（メニューとショートカット）で、ペーストボードに期待したパスが入る（FT-05）。
    /// アプリは起動引数の名前のペーストボードに書く（ユーザーのクリップボードに触れない）。
    @MainActor
    func testCopyPathPutsPathOnPasteboard() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("Sources/main.swift")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        expand("Sources", in: outline, of: app)
        let file = row("Sources/main.swift", in: outline)
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.click()

        app.menuBars.menuBarItems["Edit"].click()
        app.menuItems["Copy Path"].click()
        let absolute = launch.resolvedWorkspacePath + "/Sources/main.swift"
        XCTAssertTrue(waitForPasteboard(launch.pasteboard, toContain: absolute))

        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        XCTAssertTrue(waitForPasteboard(launch.pasteboard, toContain: "Sources/main.swift"))
    }

    /// 展開して終了し、再起動すると展開したまま開く（WS-05）。
    @MainActor
    func testExpandedStateIsRestoredAfterRelaunch() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("Sources/main.swift")
        try launch.createItem("Tests/test.swift")
        let app = makeApplication(launch)
        var outline = launchTree(app)
        expand("Sources", in: outline, of: app)
        XCTAssertTrue(row("Sources/main.swift", in: outline).waitForExistence(timeout: 5))
        quit(app)

        let saved = try XCTUnwrap(launch.savedWindowStateFiles.first)
        XCTAssertTrue(try String(contentsOf: saved, encoding: .utf8).contains("\"Sources\""))

        outline = launchTree(app)
        XCTAssertTrue(row("Sources/main.swift", in: outline).waitForExistence(timeout: 5))
        XCTAssertFalse(row("Tests/test.swift", in: outline).exists)
    }

    /// ペーストボードの文字列が `expected` になるまで待つ
    @MainActor
    private func waitForPasteboard(_ pasteboard: NSPasteboard, toContain expected: String, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pasteboard.string(forType: .string) == expected {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTFail("Pasteboard contains \(String(describing: pasteboard.string(forType: .string))), expected \(expected)")
        return false
    }
}
