import Foundation
import XCTest

/// フェーズ 2 の受け入れ（仕様 9 章の完了条件。計画 2 の 7.1）。
///
/// 「作業ツリーの変更を差分で確認し、ハンク単位でステージしてコミット・プッシュできる」を、計画 2 の 7.1 の 2 の流れ
/// （1〜8）のとおり 1 つのアプリの起動の中で確かめる。各段は前の段の状態を引き継ぐので 1 本のテストにし、段ごとに
/// `XCTContext.runActivity` で名前を付ける。制限モードの確認（7.1 の 3）は別のテストにする。
///
/// リモートは一時ディレクトリの bare リポジトリで、外へ通信しない。テストのプロセスの git は `UITestGit` で動かし、
/// アプリも `-MiketaIsolateGitConfig YES` でユーザーとシステムの git の設定を読まない。メニューを名前で探すので、英語で起動する
final class Phase2AcceptanceUITests: XCTestCase {
    /// アプリの識別子
    private enum Identifier {
        /// `FileNavigatorViewController.outlineAccessibilityIdentifier`
        static let fileTree = "file-tree"
        /// `ChangesNavigatorViewController` の一覧、状態の表示、信頼のボタン
        static let changesList = "changes-list"
        static let changesPlaceholder = "changes-placeholder"
        static let changesTrust = "changes-trust"
        /// `EditorTabBarView.accessibilityIdentifierValue`
        static let tabBar = "editor-tab-bar"
        /// `DiffViewController.tableAccessibilityIdentifier` と、ハンク見出しのボタン（`DiffLineOperation`）
        static let diffTable = "diff-table"
        static let stageHunk = "diff-hunk-stage"
        static let discardHunk = "diff-hunk-discard"
        /// `ChangesAlert.ButtonIdentifier.discard`
        static let confirmDiscard = "discard-changes-discard"
        /// `CommitViewController.Identifier.subject`
        static let commitSubject = "commit-subject"
        /// `WorkspaceToolbar.SourceControlIdentifier.push`
        static let push = "toolbar-push"
        /// `WorkspaceTrustAlert.ButtonIdentifier`
        static let restrictedMode = "trust-prompt-restricted-mode"
        static let confirmTrust = "trust-confirmation-trust"
    }

    /// 監視の変化が届いて状態を読み直すまでの待ち（FSEvents の遅れとまとめの間隔を含む）
    private static let refreshTimeout: TimeInterval = 15

    /// 8 つの関数を持つ Swift のファイル。1 つ目と 8 つ目の関数の本文を変えると、離れた 2 つのハンクになる
    private static let swiftSource = (1...8).map { "func f\($0)() {\n    print(\($0))\n}\n" }.joined(separator: "\n")
    private static let firstChange = "    print(100)"
    private static let secondChange = "    print(800)"
    private static let readme = "# Example\n"
    private static let crlfText = "one\r\ntwo\r\n"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - 準備

    /// 1. 一時ディレクトリに bare リポジトリ（リモート）と作業用のリポジトリを作る。作業用のリポジトリには `src/a.swift`、
    /// CRLF の `src/b.txt`、`README.md` を最初のコミットとして入れ、リモートへ push する。作者の名前とメールはリポジトリの
    /// 設定に書く。リモートの URL を返す
    @MainActor
    @discardableResult
    private func makeRepositories(_ launch: UITestLaunch) throws -> URL {
        let folder = launch.workspaceFolder
        let remote = launch.rootDirectory.appending(path: "remote.git", directoryHint: .isDirectory)
        try UITestGit.run(["init", "--quiet", "--bare", "--initial-branch=main", remote.path(percentEncoded: false)], in: launch.rootDirectory)
        try UITestGit.run(["init", "--quiet", "--initial-branch=main"], in: folder)
        try UITestGit.run(["config", "user.name", "Phase 2 Test"], in: folder)
        try UITestGit.run(["config", "user.email", "phase2-test@example.invalid"], in: folder)
        try write(Self.swiftSource, to: "src/a.swift", in: launch)
        try write(Self.crlfText, to: "src/b.txt", in: launch)
        try write(Self.readme, to: "README.md", in: launch)
        try UITestGit.run(["add", "--all"], in: folder)
        try UITestGit.run(["commit", "--quiet", "-m", "Initial"], in: folder)
        try UITestGit.run(["remote", "add", "origin", remote.path(percentEncoded: false)], in: folder)
        try UITestGit.run(["push", "--quiet", "--set-upstream", "origin", "main"], in: folder)
        // CRLF のファイルを変換せずに入れている（作業ツリーとインデックスの両方で CRLF）
        XCTAssertEqual(try Data(contentsOf: fileURL("src/b.txt", in: launch)), Data(Self.crlfText.utf8))
        return remote
    }

    /// 2. 起動引数でフォルダを開く。状態の保存先、UserDefaults、最近のフォルダは `UITestLaunch` が一時ディレクトリに隔離し、
    /// git の設定は `-MiketaIsolateGitConfig` で隔離する
    @MainActor
    private func makeApplication(_ launch: UITestLaunch, trustingWorkspaces: Bool = true) -> XCUIApplication {
        let app = launch.makeApplication(trustingWorkspaces: trustingWorkspaces)
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        return app
    }

    // MARK: - 受け入れの流れ

    @MainActor
    func testReviewStageCommitAndPushByHunk() throws {
        let launch = try UITestLaunch(for: self)
        let remote = try makeRepositories(launch)
        let folder = launch.workspaceFolder
        let a = fileURL("src/a.swift", in: launch)
        let app = makeApplication(launch)

        let window = XCTContext.runActivity(named: "2. フォルダを開く。サブタイトルにブランチ名が出る") { _ in
            app.launch()
            let window = UITestLaunch.workspaceWindows(of: app).firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 10))
            XCTAssertFalse(window.sheets.firstMatch.exists)
            XCTAssertTrue(window.staticTexts["main"].waitForExistence(timeout: 10))
            XCTAssertTrue(window.outlines.element(identifiedBy: Identifier.fileTree).waitForExistence(timeout: 5))
            return window
        }

        try XCTContext.runActivity(named: "3. 外で a.swift の 2 か所を変え、new.txt を作る。ナビゲータとツリーに出る") { _ in
            let changed = Self.swiftSource
                .replacingOccurrences(of: "    print(1)\n", with: Self.firstChange + "\n")
                .replacingOccurrences(of: "    print(8)\n", with: Self.secondChange + "\n")
            try Data(changed.utf8).write(to: a)
            try write("new\n", to: "src/new.txt", in: launch)

            // ツリー: src を展開して、行の状態（読み上げの値）を見る
            let tree = window.outlines.element(identifiedBy: Identifier.fileTree)
            let src = tree.descendant(identifiedBy: "src")
            XCTAssertTrue(src.waitForExistence(timeout: 5))
            src.click()
            app.typeKey(.rightArrow, modifierFlags: [])
            let treeA = tree.descendant(identifiedBy: "src/a.swift")
            let treeNew = tree.descendant(identifiedBy: "src/new.txt")
            XCTAssertTrue(treeNew.waitForExistence(timeout: Self.refreshTimeout))
            XCTAssertTrue(waitUntil(timeout: Self.refreshTimeout) { treeA.value as? String == "Modified" }, "a.swift: \(String(describing: treeA.value))")
            XCTAssertTrue(waitUntil(timeout: Self.refreshTimeout) { treeNew.value as? String == "Untracked" }, "new.txt: \(String(describing: treeNew.value))")

            // 「変更」ナビゲータ（⌘2）
            app.typeKey("2", modifierFlags: .command)
            XCTAssertTrue(window.outlines.element(identifiedBy: Identifier.changesList).waitForExistence(timeout: 10))
            XCTAssertTrue(changeRow("unstaged", "src/a.swift", in: window).waitForExistence(timeout: Self.refreshTimeout))
            XCTAssertTrue(changeRow("untracked", "src/new.txt", in: window).waitForExistence(timeout: Self.refreshTimeout))
        }

        let table = window.tables.element(identifiedBy: Identifier.diffTable)
        XCTContext.runActivity(named: "4. a.swift を選ぶと差分のタブに 2 つのハンクが出る。並列とインラインを切り替えられる") { _ in
            changeRow("unstaged", "src/a.swift", in: window).click()
            XCTAssertTrue(window.descendant(identifiedBy: Identifier.tabBar).descendant(identifiedBy: "editor-diff-tab:src/a.swift").waitForExistence(timeout: 5))
            XCTAssertTrue(table.waitForExistence(timeout: 10))
            XCTAssertTrue(waitUntil { table.buttons.matching(identifier: Identifier.stageHunk).count == 2 })

            chooseMenuItem("Show Diff Inline", in: "View", app: app)
            XCTAssertTrue(waitUntil { table.buttons.matching(identifier: Identifier.stageHunk).count == 2 })
            chooseMenuItem("Show Diff Side by Side", in: "View", app: app)
            XCTAssertTrue(waitUntil { table.buttons.matching(identifier: Identifier.stageHunk).count == 2 })
        }

        XCTContext.runActivity(named: "5. 1 つ目のハンクをステージする。インデックスに 1 つ目のハンクだけが入る") { _ in
            table.buttons.matching(identifier: Identifier.stageHunk).firstMatch.click()
            XCTAssertTrue(waitUntil {
                let staged = (try? UITestGit.run(["diff", "--cached"], in: folder)) ?? ""
                return staged.contains("+" + Self.firstChange) && !staged.contains(Self.secondChange)
            })
            XCTAssertTrue(changeRow("staged", "src/a.swift", in: window).waitForExistence(timeout: Self.refreshTimeout))
            XCTAssertTrue(changeRow("unstaged", "src/a.swift", in: window).exists)
            // 差分のタブ（作業ツリーとインデックス）には 2 つ目のハンクだけが残る
            XCTAssertTrue(waitUntil { table.buttons.matching(identifier: Identifier.stageHunk).count == 1 })
        }

        XCTContext.runActivity(named: "6. 2 つ目のハンクを破棄する。確認の後にディスクから消え、pre-discard の参照ができる") { _ in
            table.buttons.matching(identifier: Identifier.discardHunk).firstMatch.click()
            let confirm = window.sheets.buttons.element(identifiedBy: Identifier.confirmDiscard)
            XCTAssertTrue(confirm.waitForExistence(timeout: 5))
            // 確認の前は変わっていない
            XCTAssertTrue(((try? String(contentsOf: a, encoding: .utf8)) ?? "").contains(Self.secondChange))
            confirm.click()

            XCTAssertTrue(waitUntil {
                let text = (try? String(contentsOf: a, encoding: .utf8)) ?? ""
                return text.contains(Self.firstChange) && !text.contains(Self.secondChange) && text.contains("    print(8)\n")
            })
            let refs = (try? UITestGit.run(["for-each-ref", "--format=%(refname)", "refs/miketa/"], in: folder)) ?? ""
            XCTAssertTrue(refs.contains("-pre-discard"), refs)
            XCTAssertTrue(changeRow("unstaged", "src/a.swift", in: window).waitForNonExistence(timeout: Self.refreshTimeout))
        }

        try XCTContext.runActivity(named: "7. コミットの入力欄にメッセージを入れて ⌘↩ を押す。1 つ目のハンクだけがコミットされる") { _ in
            chooseMenuItem("Commit…", in: "Source Control", app: app)
            XCTAssertTrue(window.textFields.element(identifiedBy: Identifier.commitSubject).waitForExistence(timeout: 5))
            app.typeText("Change f1")
            app.typeKey(.return, modifierFlags: .command)

            XCTAssertTrue(changeRow("staged", "src/a.swift", in: window).waitForNonExistence(timeout: Self.refreshTimeout))
            let message = try UITestGit.run(["log", "-1", "--format=%B"], in: folder)
            XCTAssertEqual(message.trimmingCharacters(in: .newlines), "Change f1")
            XCTAssertEqual(try UITestGit.run(["diff", "--name-only", "HEAD~1", "HEAD"], in: folder), "src/a.swift\n")
            let committed = try UITestGit.run(["diff", "HEAD~1", "HEAD"], in: folder)
            XCTAssertTrue(committed.contains("+" + Self.firstChange))
            XCTAssertFalse(committed.contains(Self.secondChange))
            // 未追跡のファイルは残る
            XCTAssertTrue(changeRow("untracked", "src/new.txt", in: window).exists)
        }

        try XCTContext.runActivity(named: "8. push する。リモートの main がローカルの HEAD と同じになり、ahead の数が消える") { _ in
            let push = window.buttons.element(identifiedBy: Identifier.push)
            XCTAssertTrue(push.waitForExistence(timeout: 10))
            // ツールバーは項目のボタンの読み上げのラベルを項目のラベルに置き換えるので、ahead の数は値で確かめる
            XCTAssertTrue(waitForValue(of: push, matching: "value == '1 commits to push'", timeout: Self.refreshTimeout))
            push.click()

            XCTAssertTrue(waitForValue(of: push, matching: "value == nil OR NOT (value CONTAINS 'push')", timeout: 30))
            let local = try UITestGit.run(["rev-parse", "HEAD"], in: folder)
            let pushed = try UITestGit.run(["rev-parse", "main"], in: remote)
            XCTAssertEqual(pushed, local)
        }
    }

    // MARK: - 制限モード（7.1 の 3）

    /// 制限モードでは git を実行しない。リポジトリの `core.fsmonitor` に、実行されると印のファイルを書くスクリプトを置き、
    /// 信頼確認で制限モードを選んで開く。ファイルを変えても印が書かれず、「変更」ナビゲータに制限モードの説明が出る。
    /// 信頼済みに切り替えると状態が出る（WS-07、NFR-11）
    @MainActor
    func testRestrictedModeDoesNotRunGitUntilTrusted() throws {
        let launch = try UITestLaunch(for: self)
        try makeRepositories(launch)
        let folder = launch.workspaceFolder
        let marker = launch.rootDirectory.appending(path: "fsmonitor-ran")
        let script = launch.rootDirectory.appending(path: "fsmonitor.sh")
        try Data("#!/bin/sh\n/usr/bin/touch '\(marker.path(percentEncoded: false))'\nexit 1\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path(percentEncoded: false))
        try UITestGit.run(["config", "core.fsmonitor", script.path(percentEncoded: false)], in: folder)
        // テストのプロセスの git が書いた印は消しておく
        try? FileManager.default.removeItem(at: marker)

        let app = makeApplication(launch, trustingWorkspaces: false)
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let prompt = window.sheets.firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        prompt.buttons.element(identifiedBy: Identifier.restrictedMode).click()
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
        app.typeKey("2", modifierFlags: .command)

        XCTAssertTrue(window.descendant(identifiedBy: Identifier.changesPlaceholder).waitForExistence(timeout: 5))
        let trust = window.buttons.element(identifiedBy: Identifier.changesTrust)
        XCTAssertTrue(trust.exists)
        XCTAssertFalse(window.outlines.element(identifiedBy: Identifier.changesList).exists)

        // ファイルを変えても git を実行しない（印が書かれない）
        try Data("changed\n".utf8).write(to: fileURL("README.md", in: launch))
        let wrote = expectation(for: NSPredicate { _, _ in FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)) }, evaluatedWith: nil)
        wrote.isInverted = true
        wait(for: [wrote], timeout: 5)

        // 信頼済みに切り替えると（確認のシートで信頼する）、状態が出る
        trust.click()
        let confirmation = window.sheets.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons.element(identifiedBy: Identifier.confirmTrust).click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.outlines.element(identifiedBy: Identifier.changesList).waitForExistence(timeout: 10))
        XCTAssertTrue(changeRow("unstaged", "README.md", in: window).waitForExistence(timeout: Self.refreshTimeout))
        XCTAssertFalse(window.descendant(identifiedBy: Identifier.changesPlaceholder).exists)
    }

    // MARK: - 補助

    @MainActor
    private func fileURL(_ relative: String, in launch: UITestLaunch) -> URL {
        launch.workspaceFolder.appending(path: relative, directoryHint: .notDirectory)
    }

    @MainActor
    private func write(_ text: String, to relative: String, in launch: UITestLaunch) throws {
        let url = fileURL(relative, in: launch)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// 「変更」ナビゲータの行（識別子は「change-<グループ>-<リポジトリのパス>」）
    @MainActor
    private func changeRow(_ group: String, _ path: String, in window: XCUIElement) -> XCUIElement {
        window.outlines.element(identifiedBy: Identifier.changesList).descendant(identifiedBy: "change-\(group)-\(path)")
    }

    /// メニューバーの `menu` の `title` の項目を選ぶ
    @MainActor
    private func chooseMenuItem(_ title: String, in menu: String, app: XCUIApplication) {
        app.menuBars.menuBarItems[menu].click()
        let item = app.menuBars.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "“\(title)” should exist")
        XCTAssertTrue(item.isEnabled, "“\(title)” should be enabled")
        item.click()
    }

    /// `condition` が真になるまで待つ
    @MainActor
    private func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 要素の読み上げの値が条件に合うまで待つ
    private func waitForValue(of element: XCUIElement, matching format: String, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}
