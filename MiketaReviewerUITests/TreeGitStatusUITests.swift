import Foundation
import XCTest

/// ツリーの Git の状態とサブタイトル（T41。FT-03、WS-03。設計書 2.5）。
///
/// ツリーの行は相対パスを識別子にしていて、状態は読み上げの値に出る。状態の言葉を比べるので、英語で起動する
final class TreeGitStatusUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let treeIdentifier = "file-tree"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launchWindow(_ launch: UITestLaunch) -> (XCUIApplication, XCUIElement) {
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return (app, window)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        return XCTWaiter().wait(for: [expectation(for: predicate, evaluatedWith: nil)], timeout: timeout) == .completed
    }

    /// サブタイトルに現在のブランチ名が出る（WS-03）
    @MainActor
    func testSubtitleShowsBranch() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["a.txt"], branch: "feature-subtitle")
        let (_, window) = launchWindow(launch)

        XCTAssertTrue(window.staticTexts["feature-subtitle"].waitForExistence(timeout: 10))
    }

    /// 変更したファイルと未追跡のファイルの行に状態が出る（読み上げの値）。変更のないファイルには出ない（FT-03）
    @MainActor
    func testChangedFileRowShowsStatus() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["a.txt", "b.txt"])
        let (_, window) = launchWindow(launch)
        let tree = window.outlines.element(identifiedBy: Self.treeIdentifier)
        XCTAssertTrue(tree.waitForExistence(timeout: 10))

        try Data("changed\n".utf8).write(to: launch.workspaceFolder.appending(path: "a.txt"))
        try launch.createItem("new.txt")

        let changed = tree.descendant(identifiedBy: "a.txt")
        let added = tree.descendant(identifiedBy: "new.txt")
        XCTAssertTrue(added.waitForExistence(timeout: 10))
        XCTAssertTrue(waitUntil { changed.value as? String == "Modified" }, "a.txt: \(String(describing: changed.value))")
        XCTAssertTrue(waitUntil { added.value as? String == "Untracked" }, "new.txt: \(String(describing: added.value))")
        XCTAssertNotEqual(tree.descendant(identifiedBy: "b.txt").value as? String, "Modified")
    }
}
