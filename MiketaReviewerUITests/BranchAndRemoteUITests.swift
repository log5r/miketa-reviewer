import Foundation
import XCTest

/// ブランチピッカーとリモート操作（T48。GIT-05、GIT-06。設計書 2.3 の「ブランチピッカーとリモート操作」）。
///
/// メニューを名前で探すので、英語で起動する。テストのプロセスの git は `UITestGit` で動かす。
/// リモートは一時ディレクトリの bare リポジトリで、外へ通信しない
final class BranchAndRemoteUITests: XCTestCase {
    /// アプリの識別子
    private enum Identifier {
        /// `NewBranchSheetController`
        static let newBranchField = "new-branch-field"
        static let newBranchCreate = "new-branch-create"
        /// `WorkspaceToolbar.SourceControlIdentifier`
        static let push = "toolbar-push"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ launch: UITestLaunch) -> (XCUIApplication, XCUIElement) {
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return (app, window)
    }

    /// 「ソース管理」のメニューの項目を選ぶ
    @MainActor
    private func chooseSourceControlItem(_ title: String, in app: XCUIApplication) {
        app.menuBars.menuBarItems["Source Control"].click()
        let item = app.menuBars.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        XCTAssertTrue(item.isEnabled, "“\(title)” should be enabled")
        item.click()
    }

    /// 「新しいブランチ…」で作ったブランチに切り替わり、サブタイトルが変わる。テストのプロセスの git でも HEAD が変わる（GIT-05）
    @MainActor
    func testNewBranchSwitchesAndChangesSubtitle() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["a.txt"])
        let (app, window) = self.launch(launch)
        XCTAssertTrue(window.staticTexts["main"].waitForExistence(timeout: 10))

        chooseSourceControlItem("New Branch…", in: app)
        let field = app.textFields.element(identifiedBy: Identifier.newBranchField)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("topic-from-ui\r")

        XCTAssertTrue(window.staticTexts["topic-from-ui"].waitForExistence(timeout: 10))
        let head = try UITestGit.run(["symbolic-ref", "--short", "HEAD"], in: launch.workspaceFolder)
        XCTAssertEqual(head.trimmingCharacters(in: .newlines), "topic-from-ui")
    }

    /// bare リポジトリのリモートへ push すると、ツールバーのプッシュの ahead の数が消え、リモートの main が HEAD と同じになる（GIT-06）
    @MainActor
    func testPushToBareRemoteClearsAheadCount() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["a.txt"])
        let folder = launch.workspaceFolder
        let remote = launch.rootDirectory.appending(path: "remote.git", directoryHint: .isDirectory)
        try UITestGit.run(["init", "--quiet", "--bare", "--initial-branch=main", remote.path(percentEncoded: false)], in: launch.rootDirectory)
        try UITestGit.run(["remote", "add", "origin", remote.path(percentEncoded: false)], in: folder)
        try UITestGit.run(["push", "--quiet", "--set-upstream", "origin", "main"], in: folder)
        try Data("changed\n".utf8).write(to: folder.appending(path: "a.txt"))
        try UITestGit.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-am", "Second"], in: folder)

        let (_, window) = self.launch(launch)
        let push = window.buttons.element(identifiedBy: Identifier.push)
        XCTAssertTrue(push.waitForExistence(timeout: 10))
        // ツールバーは項目のボタンの読み上げのラベルを項目のラベル（「Push」）に置き換えるので、ahead の数は値で確かめる
        XCTAssertTrue(waitForValue(of: push, matching: "value == '1 commits to push'", timeout: 10))

        push.click()

        XCTAssertTrue(waitForValue(of: push, matching: "value == nil OR NOT (value CONTAINS 'push')", timeout: 20))
        let local = try UITestGit.run(["rev-parse", "HEAD"], in: folder)
        let pushed = try UITestGit.run(["rev-parse", "main"], in: remote)
        XCTAssertEqual(pushed, local)
    }

    /// 要素の読み上げの値が条件に合うまで待つ
    private func waitForValue(of element: XCUIElement, matching format: String, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}
