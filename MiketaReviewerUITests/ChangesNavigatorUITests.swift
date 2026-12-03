import Foundation
import XCTest

/// 「変更」ナビゲータ（T40。GIT-01、GIT-02、GIT-10、WS-06、WS-07。設計書 2.3）。
///
/// 行はアプリが「change-<グループ>-<リポジトリのパス>」を識別子にしている。メニューを名前で探すので、英語で起動する。
/// テストのプロセスの git は、ユーザーとシステムの設定を読まないようにして動かす（アプリも `-MiketaIsolateGitConfig YES` で同じにする）
final class ChangesNavigatorUITests: XCTestCase {
    /// アプリの `ChangesNavigatorViewController` の識別子
    private enum Identifier {
        static let list = "changes-list"
        static let placeholder = "changes-placeholder"
        static let trust = "changes-trust"
        static let createRepository = "changes-create-repository"
    }

    /// アプリの `WorkspaceTrustAlert.ButtonIdentifier.restrictedMode`
    private static let restrictedModeButton = "trust-prompt-restricted-mode"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func makeApplication(_ launch: UITestLaunch, trustingWorkspaces: Bool = true) -> XCUIApplication {
        let app = launch.makeApplication(trustingWorkspaces: trustingWorkspaces)
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        return app
    }

    /// 起動して「変更」ナビゲータに切り替え、ワークスペースのウィンドウを返す
    @MainActor
    private func launchChanges(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        showChangesNavigator(app)
        return window
    }

    /// 「表示」>「ナビゲータ」>「変更」（⌘2）
    @MainActor
    private func showChangesNavigator(_ app: XCUIApplication) {
        app.typeKey("2", modifierFlags: .command)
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

    @MainActor
    private func row(_ group: String, _ path: String, in window: XCUIElement) -> XCUIElement {
        window.outlines.element(identifiedBy: Identifier.list).descendant(identifiedBy: "change-\(group)-\(path)")
    }

    // MARK: - テストのプロセスの git

    /// `arguments` を `folder` で実行し、標準出力を返す。終了コードが 0 でなければ失敗にする
    @discardableResult
    private func git(_ arguments: [String], in folder: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(arguments.joined(separator: " ")) failed", file: file, line: line)
        return String(decoding: data, as: UTF8.self)
    }

    /// 開くためのフォルダをリポジトリにし、`files` を最初のコミットに入れる
    @MainActor
    private func makeRepository(_ launch: UITestLaunch, files: [String]) throws {
        let folder = launch.workspaceFolder
        try git(["init", "--quiet", "--initial-branch=main"], in: folder)
        for file in files {
            try launch.createItem(file)
        }
        try git(["add", "--all"], in: folder)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-m", "Initial"], in: folder)
    }

    // MARK: - テスト

    /// テストのプロセスでファイルを変えると「未ステージ」に出る。「ソース管理」>「ステージ」で「ステージ済み」に移り、
    /// テストのプロセスの `git diff --cached` に出る（GIT-01、GIT-02）
    @MainActor
    func testStagingMovesChangeToStaged() throws {
        let launch = try UITestLaunch(for: self)
        try makeRepository(launch, files: ["a.txt", "b.txt"])
        let app = makeApplication(launch)
        let window = launchChanges(app)
        XCTAssertTrue(window.outlines.element(identifiedBy: Identifier.list).waitForExistence(timeout: 10))

        try Data("changed\n".utf8).write(to: launch.workspaceFolder.appending(path: "a.txt"))

        let unstaged = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(unstaged.waitForExistence(timeout: 10))
        XCTAssertFalse(row("unstaged", "b.txt", in: window).exists)

        unstaged.click()
        chooseSourceControlItem("Stage", in: app)

        XCTAssertTrue(row("staged", "a.txt", in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(unstaged.waitForNonExistence(timeout: 5))
        let cached = try git(["diff", "--cached", "--name-only"], in: launch.workspaceFolder)
        XCTAssertEqual(cached, "a.txt\n")
    }

    /// リポジトリでないフォルダでは `git init` の提案が出て、押すとリポジトリになる（WS-06、GIT-10）
    @MainActor
    func testCreatingRepositoryFromPlaceholder() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("a.txt")
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let button = window.buttons.element(identifiedBy: Identifier.createRepository)
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.click()

        // リポジトリになり、ファイルは「未追跡」に出る
        XCTAssertTrue(row("untracked", "a.txt", in: window).waitForExistence(timeout: 10))
        XCTAssertFalse(button.exists)
        let root = try git(["rev-parse", "--show-toplevel"], in: launch.workspaceFolder)
        XCTAssertEqual(root.trimmingCharacters(in: .newlines), launch.resolvedWorkspacePath)
    }

    /// 制限モードでは説明と信頼のボタンが出て、git を実行しない（WS-07）。
    ///
    /// リポジトリの `core.fsmonitor` に、実行されると印のファイルを書くスクリプトを置く。git が状態を読むと印が書かれる
    @MainActor
    func testRestrictedModeExplainsAndDoesNotRunGit() throws {
        let launch = try UITestLaunch(for: self)
        try makeRepository(launch, files: ["a.txt"])
        let marker = launch.rootDirectory.appending(path: "fsmonitor-ran")
        let script = launch.rootDirectory.appending(path: "fsmonitor.sh")
        try Data("#!/bin/sh\n/usr/bin/touch '\(marker.path(percentEncoded: false))'\nexit 1\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path(percentEncoded: false))
        try git(["config", "core.fsmonitor", script.path(percentEncoded: false)], in: launch.workspaceFolder)

        let app = makeApplication(launch, trustingWorkspaces: false)
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons.element(identifiedBy: Self.restrictedModeButton).click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        showChangesNavigator(app)

        XCTAssertTrue(window.descendant(identifiedBy: Identifier.placeholder).waitForExistence(timeout: 5))
        XCTAssertTrue(window.buttons.element(identifiedBy: Identifier.trust).exists)
        XCTAssertFalse(window.outlines.element(identifiedBy: Identifier.list).exists)

        // ファイルを変えても git を実行しない
        try Data("changed\n".utf8).write(to: launch.workspaceFolder.appending(path: "a.txt"))
        let wrote = expectation(for: NSPredicate { _, _ in FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)) }, evaluatedWith: nil)
        wrote.isInverted = true
        wait(for: [wrote], timeout: 3)
    }
}
