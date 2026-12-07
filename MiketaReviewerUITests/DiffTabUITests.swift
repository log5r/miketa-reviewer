import Foundation
import XCTest

/// 差分のタブ（T43。DF-13、DF-17、WS-05。設計書 2.5 の「差分のタブ」）。
///
/// 「変更」ナビゲータの行（識別子「change-<グループ>-<リポジトリのパス>」）をクリックして開く。差分のタブは識別子
/// `editor-diff-tab:<相対パス>`（ワークスペースの外は `editor-outside-diff-tab:<リポジトリのパス>`。T55）、比較対象のポップアップボタンは `diff-comparison`、差分の表は `diff-table`、
/// 差分を出さないときの案内は `diff-notice`。メニューを名前で探すので、英語で起動する
final class DiffTabUITests: XCTestCase {
    private enum Identifier {
        static let changesList = "changes-list"
        static let tabBar = "editor-tab-bar"
        static let comparison = "diff-comparison"
        static let table = "diff-table"
        static let notice = "diff-notice"
        static let stageHunk = "diff-hunk-stage"
        static let discardHunk = "diff-hunk-discard"
        static let confirmDiscard = "discard-changes-discard"
        static let comment = "diff-comment"
        static let commentText = "diff-comment-text"
        static let commentSave = "diff-comment-save"
        static let reviewDrafts = "agent-review-drafts"
        static let reviewDraftsList = "agent-review-drafts-list"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func makeApplication(_ launch: UITestLaunch) -> XCUIApplication {
        let app = launch.makeApplication(trustingWorkspaces: true)
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        return app
    }

    /// 起動して「変更」ナビゲータ（⌘2）に切り替え、ワークスペースのウィンドウを返す
    @MainActor
    private func launchChanges(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(window.outlines.element(identifiedBy: Identifier.changesList).waitForExistence(timeout: 10))
        return window
    }

    /// 2 つのファイルをコミットしてから作業ツリーで変える
    @MainActor
    private func makeChangedRepository(_ launch: UITestLaunch) throws {
        try UITestGit.makeRepository(launch, files: ["a.txt", "b.txt"])
        try Data("text\nchanged a\n".utf8).write(to: launch.workspaceFolder.appending(path: "a.txt"))
        try Data("text\nchanged b\n".utf8).write(to: launch.workspaceFolder.appending(path: "b.txt"))
    }

    @MainActor
    private func row(_ group: String, _ path: String, in window: XCUIElement) -> XCUIElement {
        window.outlines.element(identifiedBy: Identifier.changesList).descendant(identifiedBy: "change-\(group)-\(path)")
    }

    @MainActor
    private func diffTab(_ path: String, in window: XCUIElement) -> XCUIElement {
        window.descendant(identifiedBy: Identifier.tabBar).descendant(identifiedBy: "editor-diff-tab:\(path)")
    }

    @MainActor
    private func comparison(in window: XCUIElement) -> XCUIElement {
        window.popUpButtons.element(identifiedBy: Identifier.comparison)
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe expected: String, timeout: TimeInterval = 10) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    // MARK: - テスト

    /// 行のシングルクリックはプレビューで開き、次のクリックで置き換わる。ダブルクリックは固定になる（DF-13）。
    /// 未ステージの比較の既定は「作業ツリーとインデックス」で、差分の表が出る
    @MainActor
    func testClickingChangeOpensDiffTab() throws {
        let launch = try UITestLaunch(for: self)
        try makeChangedRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let a = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 10))
        a.click()
        XCTAssertTrue(diffTab("a.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(window.tables.element(identifiedBy: Identifier.table).waitForExistence(timeout: 10))
        XCTAssertTrue(waitForValue(of: comparison(in: window), toBe: "Working Tree vs. Index"))

        // プレビューは置き換わる
        row("unstaged", "b.txt", in: window).click()
        XCTAssertTrue(diffTab("b.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(diffTab("a.txt", in: window).waitForNonExistence(timeout: 5))

        // ダブルクリックで固定にすると、次のクリックは別のタブで開く
        row("unstaged", "b.txt", in: window).doubleClick()
        a.click()
        XCTAssertTrue(diffTab("a.txt", in: window).waitForExistence(timeout: 5))
        XCTAssertTrue(diffTab("b.txt", in: window).exists)
    }

    /// ポップアップで比較対象を変える。未ステージだけの変更を「インデックスと HEAD」で比べると「変更なし」の案内が出る。
    /// 再起動すると、差分のタブと比較対象が戻る（WS-05）
    @MainActor
    func testComparisonIsChosenAndRestored() throws {
        let launch = try UITestLaunch(for: self)
        try makeChangedRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let a = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 10))
        a.doubleClick()
        let popUp = comparison(in: window)
        XCTAssertTrue(popUp.waitForExistence(timeout: 5))
        popUp.click()
        let item = popUp.menuItems["Index vs. HEAD"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        XCTAssertTrue(window.descendant(identifiedBy: Identifier.notice).waitForExistence(timeout: 10))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launch()
        let restored = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 10))
        XCTAssertTrue(diffTab("a.txt", in: restored).waitForExistence(timeout: 10))
        XCTAssertTrue(waitForValue(of: comparison(in: restored), toBe: "Index vs. HEAD"))
    }

    /// サブフォルダを開いたワークスペースで、外の変更の行をクリックすると差分のタブが開き、再起動の後に戻る（T55。K6、WS-05）。
    /// 外の差分のタブの識別子は `editor-outside-diff-tab:<リポジトリのパス>`
    @MainActor
    func testOutsideChangeOpensDiffTabAndIsRestored() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["README.md", "app/a.txt"])
        try Data("text\nchanged outside\n".utf8).write(to: launch.workspaceFolder.appending(path: "README.md"))
        let subfolder = launch.workspaceFolder.appending(path: "app", directoryHint: .isDirectory)
        let app = launch.makeApplication(opening: [subfolder.path(percentEncoded: false)], trustingWorkspaces: true)
        app.launchArguments += ["-AppleLanguages", "(en)", "-MiketaIsolateGitConfig", "YES"]
        let window = launchChanges(app)

        let readme = row("unstaged", "README.md", in: window)
        XCTAssertTrue(readme.waitForExistence(timeout: 10))
        readme.doubleClick()
        let tab = window.descendant(identifiedBy: Identifier.tabBar).descendant(identifiedBy: "editor-outside-diff-tab:README.md")
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        XCTAssertTrue(window.tables.element(identifiedBy: Identifier.table).waitForExistence(timeout: 10))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launch()
        let restored = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 10))
        let restoredTab = restored.descendant(identifiedBy: Identifier.tabBar).descendant(identifiedBy: "editor-outside-diff-tab:README.md")
        XCTAssertTrue(restoredTab.waitForExistence(timeout: 10))
        XCTAssertTrue(restored.tables.element(identifiedBy: Identifier.table).waitForExistence(timeout: 10))
    }

    /// 表示メニューで並べる表示とインラインを切り替える（T42 の切り替えを差分のタブから使う）
    @MainActor
    func testViewMenuTogglesLayout() throws {
        let launch = try UITestLaunch(for: self)
        try makeChangedRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let a = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 10))
        a.click()
        XCTAssertTrue(window.tables.element(identifiedBy: Identifier.table).waitForExistence(timeout: 10))

        app.menuBars.menuBarItems["View"].click()
        let inline = app.menuBars.menuItems["Show Diff Inline"]
        XCTAssertTrue(inline.waitForExistence(timeout: 5))
        XCTAssertTrue(inline.isEnabled)
        inline.click()

        app.menuBars.menuBarItems["View"].click()
        XCTAssertTrue(app.menuBars.menuItems["Show Diff Side by Side"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    /// キーボード（⌃⌥⌘↓、表示 > 次の変更）で次の変更へ移り、変更の行を選ぶ。ファイルの最後の変更の次は、
    /// 「変更」ナビゲータの次のファイルの差分を開く（T45。DF-06）
    @MainActor
    func testKeyboardMovesToNextChange() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["a.txt", "b.txt"])
        // a.txt を 40 行にしてコミットし、離れた 2 か所（3 行目と 35 行目）を変える
        var lines = (1...40).map { "line \($0)" }
        let a = launch.workspaceFolder.appending(path: "a.txt")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: a)
        try UITestGit.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-am", "Lines"], in: launch.workspaceFolder)
        lines[2] = "changed 3"
        lines[34] = "changed 35"
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: a)
        try Data("text\nchanged b\n".utf8).write(to: launch.workspaceFolder.appending(path: "b.txt"))
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let row = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let table = window.tables.element(identifiedBy: Identifier.table)
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        let selected = table.tableRows.matching(NSPredicate(format: "selected == true"))
        func selectedRowContains(_ text: String) -> Bool {
            let match = selected.firstMatch.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            return match.waitForExistence(timeout: 5)
        }

        app.typeKey(.downArrow, modifierFlags: [.control, .option, .command])
        XCTAssertTrue(selectedRowContains("changed 3"))
        app.typeKey(.downArrow, modifierFlags: [.control, .option, .command])
        XCTAssertTrue(selectedRowContains("changed 35"))

        // 最後の変更の次は b.txt の差分（プレビューなので a.txt のタブと置き換わる）
        app.typeKey(.downArrow, modifierFlags: [.control, .option, .command])
        XCTAssertTrue(diffTab("b.txt", in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(selectedRowContains("changed b"))
    }

    /// a.txt を 40 行にしてコミットし、離れた 2 か所（3 行目と 35 行目）を変える。b.txt も変える
    @MainActor
    private func makeTwoHunkRepository(_ launch: UITestLaunch) throws -> URL {
        try UITestGit.makeRepository(launch, files: ["a.txt", "b.txt"])
        var lines = (1...40).map { "line \($0)" }
        let a = launch.workspaceFolder.appending(path: "a.txt")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: a)
        try UITestGit.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-am", "Lines"], in: launch.workspaceFolder)
        lines[2] = "changed 3"
        lines[34] = "changed 35"
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: a)
        return a
    }

    /// `condition` が真になるまで待つ
    @MainActor
    private func wait(timeout: TimeInterval = 10, until condition: @escaping () -> Bool) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// ハンク見出しの「ハンクをステージ」で、そのハンクだけがインデックスに入る（T46。DF-15）
    @MainActor
    func testHunkButtonStagesOnlyThatHunk() throws {
        let launch = try UITestLaunch(for: self)
        _ = try makeTwoHunkRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let row = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let table = window.tables.element(identifiedBy: Identifier.table)
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        let stage = table.buttons.matching(identifier: Identifier.stageHunk).firstMatch
        XCTAssertTrue(stage.waitForExistence(timeout: 10))
        stage.click()

        let folder = launch.workspaceFolder
        XCTAssertTrue(wait {
            let staged = (try? UITestGit.run(["diff", "--cached"], in: folder)) ?? ""
            return staged.contains("+changed 3") && !staged.contains("changed 35")
        })
        let unstaged = try UITestGit.run(["diff"], in: folder)
        XCTAssertTrue(unstaged.contains("+changed 35"))
        XCTAssertFalse(unstaged.contains("changed 3\n"))
    }

    /// 変更の行を選んで「エージェント > コメントを追加…」（⌃⌘C）で書き、⌘Return で保存すると、差分にコメントの行が出て、
    /// 対話パネルの入力欄の上に「コメントの下書き（1 件）」が出る。押すと一覧が出る（T71。RV-02、DF-16）
    @MainActor
    func testAddingACommentShowsItsRowAndTheDraftsButton() throws {
        let launch = try UITestLaunch(for: self)
        try makeChangedRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let row = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let table = window.tables.element(identifiedBy: Identifier.table)
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        // 最初の変更を選ぶ
        app.typeKey(.downArrow, modifierFlags: [.control, .option, .command])
        let selected = table.tableRows.matching(NSPredicate(format: "selected == true")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5))

        app.typeKey("c", modifierFlags: [.control, .command])
        let text = table.textViews.element(identifiedBy: Identifier.commentText)
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.typeText("Please rename this line.")
        self.row("unstaged", "b.txt", in: window).click()
        row.click()
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertEqual(text.value as? String, "Please rename this line.")
        text.click()
        app.typeKey(.return, modifierFlags: .command)

        let comment = table.descendant(identifiedBy: Identifier.comment)
        XCTAssertTrue(comment.waitForExistence(timeout: 5))
        XCTAssertTrue(comment.staticTexts["Please rename this line."].waitForExistence(timeout: 5))
        XCTAssertFalse(table.textViews.element(identifiedBy: Identifier.commentText).exists)

        let drafts = window.buttons.element(identifiedBy: Identifier.reviewDrafts)
        XCTAssertTrue(drafts.waitForExistence(timeout: 5))
        XCTAssertEqual(drafts.title, "Comment Drafts (1)")
        table.buttons.matching(identifier: Identifier.stageHunk).firstMatch.click()
        let staged = self.row("staged", "a.txt", in: window)
        XCTAssertTrue(staged.waitForExistence(timeout: 5))
        staged.click()
        XCTAssertTrue(waitForValue(of: comparison(in: window), toBe: "Index vs. HEAD"))
        drafts.click()
        XCTAssertTrue(app.descendant(identifiedBy: Identifier.reviewDraftsList).waitForExistence(timeout: 5))
        XCTAssertEqual(app.popUpButtons["agent-review-drafts-target"].value as? String, "New Session")
        app.buttons["agent-review-drafts-open"].click()
        XCTAssertTrue(comment.staticTexts["Please rename this line."].waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(of: comparison(in: window), toBe: "Index vs. HEAD"))
    }

    /// 「ハンクを破棄…」は確認のシートを出し、破棄するとディスクのそのハンクだけが戻る（T46。GIT-03、NFR-06）
    @MainActor
    func testHunkDiscardAsksAndRestoresTheFile() throws {
        let launch = try UITestLaunch(for: self)
        let a = try makeTwoHunkRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        let row = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let table = window.tables.element(identifiedBy: Identifier.table)
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        let discard = table.buttons.matching(identifier: Identifier.discardHunk).firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 10))
        discard.click()

        let confirm = window.sheets.buttons.element(identifiedBy: Identifier.confirmDiscard)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        // 確認の前は変わっていない
        XCTAssertTrue(try String(contentsOf: a, encoding: .utf8).contains("changed 3\n"))
        confirm.click()

        // 「changed 3」は「changed 35」にも含まれるので、行の終わりまで比べる
        XCTAssertTrue(wait {
            let text = (try? String(contentsOf: a, encoding: .utf8)) ?? ""
            return text.contains("line 3\n") && !text.contains("changed 3\n") && text.contains("changed 35\n")
        })
    }

    /// 設定の「差分」で既定のレイアウトをインラインにすると、次に開く差分のタブはインラインで始まる（T52。SET-04）。
    /// 設定ウィンドウの識別子は `settings-window`、ペインはツールバーのボタン「Diff」、既定のレイアウトのポップアップは
    /// `settings-diff-layout`
    @MainActor
    func testDefaultLayoutSettingAppliesToTheNextDiffTab() throws {
        let launch = try UITestLaunch(for: self)
        try makeChangedRepository(launch)
        let app = makeApplication(launch)
        let window = launchChanges(app)

        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.matching(exactIdentifier: "settings-window").firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let diffPane = settings.toolbars.buttons["Diff"]
        XCTAssertTrue(diffPane.waitForExistence(timeout: 5))
        diffPane.click()
        let layout = settings.popUpButtons.element(identifiedBy: "settings-diff-layout")
        XCTAssertTrue(layout.waitForExistence(timeout: 5))
        layout.click()
        let inline = layout.menuItems["Inline"]
        XCTAssertTrue(inline.waitForExistence(timeout: 5))
        inline.click()
        XCTAssertTrue(waitForValue(of: layout, toBe: "Inline", timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))

        let a = row("unstaged", "a.txt", in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 10))
        a.click()
        XCTAssertTrue(window.tables.element(identifiedBy: Identifier.table).waitForExistence(timeout: 10))

        // インラインで始まったので、表示メニューの項目は「並べて表示」に切り替える項目になる
        app.menuBars.menuBarItems["View"].click()
        XCTAssertTrue(app.menuBars.menuItems["Show Diff Side by Side"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }
}
