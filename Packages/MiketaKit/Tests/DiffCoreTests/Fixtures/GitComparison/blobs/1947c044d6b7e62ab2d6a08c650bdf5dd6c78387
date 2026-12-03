import AppKit
import XCTest

/// クイックオープン（NAV-01。設計書 2.3、2.5）。
///
/// パネルの識別子は `quick-open-panel`、検索フィールドは `quick-open-field`、候補の行は `quick-open-result:<相対パス>`、
/// タブは `editor-tab:<相対パス>`、テキストビューは `code-text-view`。英語で起動する。
final class QuickOpenUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `QuickOpenPanelController` の識別子
    private static let panelIdentifier = "quick-open-panel"
    private static let fieldIdentifier = "quick-open-field"
    private static let resultPrefix = "quick-open-result:"
    /// アプリの `EditorTabBarView.accessibilityIdentifierValue`
    private static let tabBarIdentifier = "editor-tab-bar"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe expected: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// ⇧⌘O で出し、名前の一部を打って Return で開くと、固定のタブで開き、パネルが閉じ、エディタに打てる。
    @MainActor
    func testShiftCommandOOpensTypedFileInPinnedTab() throws {
        let launch = try UITestLaunch(for: self)
        let target = "Sources/Alpha/QuickTarget.swift"
        let url = launch.workspaceFolder.appending(path: target, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("let x = 1".utf8).write(to: url)
        try launch.createItem("Sources/Other.swift")
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()

        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.outlines[Self.outlineIdentifier].waitForExistence(timeout: 5))

        app.typeKey("o", modifierFlags: [.command, .shift])
        let field = app.descendants(matching: .any).matching(identifier: Self.fieldIdentifier).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // フォーカスは検索フィールドにある
        app.typeText("qtarg")
        let row = app.descendants(matching: .any).matching(identifier: Self.resultPrefix + target).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))

        app.typeKey(.return, modifierFlags: [])
        let tab = window.descendants(matching: .any).matching(identifier: Self.tabBarIdentifier).firstMatch
            .descendants(matching: .any).matching(identifier: "editor-tab:\(target)").firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        let panel = app.descendants(matching: .any).matching(identifier: Self.panelIdentifier).firstMatch
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))

        // 開いたタブのエディタにフォーカスが移っている（打った文字が先頭に入る）
        let editor = window.textViews.matching(identifier: Self.textViewIdentifier).firstMatch
        XCTAssertTrue(waitForValue(of: editor, toBe: "let x = 1"))
        app.typeText("!")
        XCTAssertTrue(waitForValue(of: editor, toBe: "!let x = 1"))
    }
}
