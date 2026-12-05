import Foundation
import XCTest

/// 進行中の操作のバナー（T49。GIT-09。設計書 2.3 の「進行中の操作のバナー」）。
///
/// テストのプロセスの git（`UITestGit`）で競合するマージを起こしてから開く。ユーザーの git の設定は読まない
final class OperationBannerUITests: XCTestCase {
    /// アプリの識別子
    private enum Identifier {
        /// `EditorBannerKind.inProgressOperation`
        static let banner = "operation-banner"
        /// `OperationBannerContent.Command`
        static let commitMerge = "operation-banner-continue"
        static let abort = "operation-banner-abort"
        /// `SourceControlAlert.Identifier`
        static let abortConfirm = "operation-abort-confirm"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// `a.txt` の同じ行を、main と topic で別々に変えてコミットし、main で topic をマージして競合させる
    @MainActor
    private func makeConflictingMerge(_ launch: UITestLaunch) throws {
        let folder = launch.workspaceFolder
        let file = folder.appending(path: "a.txt")
        try UITestGit.makeRepository(launch, files: ["a.txt"])
        let commit = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-am"]
        try UITestGit.run(["switch", "--quiet", "--create", "topic"], in: folder)
        try Data("topic\n".utf8).write(to: file)
        try UITestGit.run(commit + ["Topic"], in: folder)
        try UITestGit.run(["switch", "--quiet", "main"], in: folder)
        try Data("main\n".utf8).write(to: file)
        try UITestGit.run(commit + ["Main"], in: folder)
        try UITestGit.run(["merge", "--no-edit", "topic"], in: folder, expectingSuccess: false)
        XCTAssertFalse(try UITestGit.run(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: folder, expectingSuccess: false).isEmpty)
    }

    /// 競合するマージの途中で開くとバナーが出て、競合が残っている間は「マージをコミット…」を押せない。
    /// 「中止…」で確かめてから中止すると、バナーが消え、ファイルがマージの前に戻る（GIT-09）
    @MainActor
    func testAbortingConflictingMergeRemovesBannerAndRestoresFile() throws {
        let launch = try UITestLaunch(for: self)
        try makeConflictingMerge(launch)
        let folder = launch.workspaceFolder

        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))

        let banner = window.descendant(identifiedBy: Identifier.banner)
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertFalse(window.buttons.element(identifiedBy: Identifier.commitMerge).isEnabled)

        window.buttons.element(identifiedBy: Identifier.abort).click()
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons.element(identifiedBy: Identifier.abortConfirm).click()

        XCTAssertTrue(banner.waitForNonExistence(timeout: 10))
        XCTAssertEqual(try String(contentsOf: folder.appending(path: "a.txt"), encoding: .utf8), "main\n")
        XCTAssertTrue(try UITestGit.run(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: folder, expectingSuccess: false).isEmpty)
    }
}
