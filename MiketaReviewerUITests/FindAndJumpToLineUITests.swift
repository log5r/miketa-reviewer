import AppKit
import XCTest

/// ファイル内の検索・置換と行へ移動（ED-03。設計書 2.3）。
///
/// 検索バーは `NSTextView` の標準のもの（`NSTextFinder`）。検索文字列はシステムの検索ペーストボードに書かれ、
/// ユーザーのすべてのアプリで共有されるので、検索欄と置換欄には入力しない（設計書 10.2）。検索バーを出すと
/// 同じ内容が書き戻される（`changeCount` だけが進む）。検索と置換の結果は手で確かめる。
/// 行へ移動のシートは識別子 `jump-to-line-sheet`、欄は `jump-to-line-field`。メニューを名前で探すので、英語で起動する。
final class FindAndJumpToLineUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"
    /// アプリの `LineJumpSheetController.fieldIdentifier`
    private static let lineFieldIdentifier = "jump-to-line-field"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launchWindow(_ launch: UITestLaunch, files: [String: String]) throws -> (XCUIApplication, XCUIElement) {
        for (relative, contents) in files {
            let url = launch.workspaceFolder.appending(path: relative, directoryHint: .notDirectory)
            try Data(contents.utf8).write(to: url)
        }
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.outlines.element(identifiedBy: Self.outlineIdentifier).waitForExistence(timeout: 5))
        return (app, window)
    }

    @MainActor
    private func row(_ path: String, in window: XCUIElement) -> XCUIElement {
        let row = window.outlines.element(identifiedBy: Self.outlineIdentifier).descendant(identifiedBy: path)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        return row
    }

    @MainActor
    private func textView(in window: XCUIElement) -> XCUIElement {
        window.textViews.element(identifiedBy: Self.textViewIdentifier)
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe expected: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForNonExistence(of element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// ツリーでファイルを開いた直後（フォーカスはツリー）に ⌘F を押すと、エディタに検索バーが出て、⌥⌘F で置換の欄も出る。
    /// 「Done」で閉じる。置換の結果（入力が要る）は手で確かめる（クラスの説明）
    @MainActor
    func testFindBarAppearsWithReplaceField() throws {
        let launch = try UITestLaunch(for: self)
        let (app, window) = try launchWindow(launch, files: ["a.txt": "alpha beta alpha"])
        row("a.txt", in: window).click()
        let editor = textView(in: window)
        XCTAssertTrue(waitForValue(of: editor, toBe: "alpha beta alpha"))

        // フォーカスはツリーのまま。検索の項目はウィンドウの段が受けてエディタへ渡す
        app.typeKey("f", modifierFlags: .command)
        let searchField = window.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))

        app.typeKey("f", modifierFlags: [.command, .option])
        let replaceField = window.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Replace")).firstMatch
        XCTAssertTrue(replaceField.waitForExistence(timeout: 5))

        window.buttons["Done"].click()
        XCTAssertTrue(waitForNonExistence(of: searchField))
        XCTAssertTrue(waitForValue(of: editor, toBe: "alpha beta alpha"))
    }

    /// フォーカスがツリーにあっても ⌘L でシートが出て、行番号を入れて Return を押すとその行の先頭に移り、
    /// エディタに打てる（CRLF の文書）。Esc ではシートが閉じるだけ
    @MainActor
    func testJumpToLineMovesToTheStartOfTheLine() throws {
        let launch = try UITestLaunch(for: self)
        let text = "one\r\ntwo\r\nthree\r\nfour"
        let (app, window) = try launchWindow(launch, files: ["lines.txt": text])
        row("lines.txt", in: window).click()
        let editor = textView(in: window)
        XCTAssertTrue(waitForValue(of: editor, toBe: text))

        // Esc で閉じる
        app.typeKey("l", modifierFlags: .command)
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitForNonExistence(of: sheet))

        // 行番号を入れて Return（欄の初期値は全体が選ばれている）
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let field = sheet.textFields.element(identifiedBy: Self.lineFieldIdentifier)
        XCTAssertTrue(field.exists)
        XCTAssertEqual(field.value as? String, "1")
        app.typeText("3")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitForNonExistence(of: sheet))

        // エディタにフォーカスが戻り、3 行目の先頭に打てる
        app.typeText("!")
        XCTAssertTrue(waitForValue(of: editor, toBe: "one\r\ntwo\r\n!three\r\nfour"))
    }
}
