import AppKit
import XCTest

/// 日本語の環境で、主な画面に訳していない英語が残っていないこと（NFR-10。T24）。
///
/// `-AppleLanguages (ja)` で起動し、画面の要素のスナップショットからラベル、題、値、プレースホルダを集める。
/// ファイル名やフォルダ名、製品名、記号など、英字のままでよい語（`allowedWords`）を除いた後に、英字が 2 文字以上
/// 続く部分が残る文字列を、訳していない文言として報告する。本文（テキストビューの値）は集めない。
/// 見る画面: ウェルカムウィンドウ、ワークスペースのウィンドウ（メニューバーの各メニューとサブメニュー、ツールバー、
/// ツリーのコンテキストメニュー、タブ）、設定ウィンドウの 5 つのペイン、信頼確認のシートと制限モードの表示、
/// クイックオープン、外部変更のバナー（衝突、ディスク上にない）。フェーズ 2 の画面（T53）: 「変更」ナビゲータとその
/// コンテキストメニュー、コミットの入力欄、ブランチピッカー、差分のタブと比較対象のメニュー、進行中の操作のバナー
final class JapaneseLocalizationUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `EditorTabBarView.accessibilityIdentifierValue`
    private static let tabBarIdentifier = "editor-tab-bar"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"
    /// アプリの `SettingsWindowController.windowIdentifier`
    private static let settingsWindowIdentifier = "settings-window"
    /// アプリの `QuickOpenPanelController` のパネルと検索フィールド
    private static let quickOpenPanelIdentifier = "quick-open-panel"
    private static let quickOpenFieldIdentifier = "quick-open-field"
    /// アプリの `EditorBannerKind` の識別子
    private static let conflictBannerIdentifier = "disk-conflict-banner"
    private static let missingBannerIdentifier = "missing-file-banner"
    /// アプリの `RestrictedModeIndicator` の識別子
    private static let restrictedModeIndicatorIdentifier = "toolbar-restricted-mode"
    /// アプリの `SettingsIdentifier.gitStatus`。見つけた git のパスと版（データ）なので文言を集めない
    private static let gitStatusIdentifier = "settings-git-status"
    /// アプリの `ChangesNavigatorViewController.outlineAccessibilityIdentifier`
    private static let changesListIdentifier = "changes-list"
    /// アプリの `CommitViewController.Identifier.subject`（入力欄の入れ物は読み上げの要素にならないので、件名の欄で探す）
    private static let commitSubjectIdentifier = "commit-subject"
    /// アプリの `WorkspaceToolbar.SourceControlIdentifier.branchPicker`
    private static let branchPickerIdentifier = "toolbar-branch-picker"
    /// アプリの `DiffTabViewController.comparisonAccessibilityIdentifier` と `DiffViewController.tableAccessibilityIdentifier`
    private static let diffComparisonIdentifier = "diff-comparison"
    private static let diffTableIdentifier = "diff-table"
    /// アプリの `EditorBannerKind.inProgressOperation`
    private static let operationBannerIdentifier = "operation-banner"
    /// 監視の変化が届くまでの待ち（FSEvents の遅れとまとめの間隔を含む）
    private static let watchTimeout: TimeInterval = 10

    /// 英字のままでよい語。製品名とコマンドの名前（「Claude Code」と、設定の説明にある `claude`。T64、T75）、
    /// ファイルの形式や規格の名前、macOS の日本語の表示でも英字のままの名前（「Dock」。T74 の通知の設定）
    private static let allowedWords = [
        "MiketaReviewer", "Miketa", "Claude Code", "claude", "UTF-8", "CRLF", "LF", "CR", "SF Mono", "Git", "MCP",
        "Finder", "Mac", "macOS", "Dock", "Tab", "Return", "Esc", "Option", "Shift", "Command", "Control",
    ]

    /// Git の画面（T53）で英字のままでよい語。git の用語とコマンドの名前（「HEAD」「detached HEAD」、コミットの入力欄の
    /// 「Amend」「Sign-off」。設計書 2.3 の「コミットの入力欄」）、設定の説明にある名前（「PATH」「/usr/bin/git」「git gui」）、
    /// このテストのブランチの名前
    private static let gitWords = [
        "detached HEAD", "HEAD", "Amend", "Sign-off", "PATH", "/usr/bin/git", "git gui", "main", "topic",
    ]

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    // MARK: - 起動

    /// 開くためのフォルダに置くファイル
    private static let fixtureFiles = ["alpha.txt", "beta.txt", "Sources/main.swift"]

    @MainActor
    private func makeApplication(_ launch: UITestLaunch, opening folders: [String]? = nil, trusting: Bool = true) throws -> XCUIApplication {
        for file in Self.fixtureFiles {
            try launch.createItem(file)
        }
        let app = launch.makeApplication(opening: folders, trustingWorkspaces: trusting)
        app.launchArguments += ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        return app
    }

    @MainActor
    private func launchWindow(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.outlines.element(identifiedBy: Self.outlineIdentifier).waitForExistence(timeout: 5))
        return window
    }

    /// 英字のままでよい語に、このテストのファイル名とフォルダ名を足したもの
    @MainActor
    private func allowedWords(for launch: UITestLaunch) -> [String] {
        let names = Self.fixtureFiles.flatMap { $0.split(separator: "/").map(String.init) }
        return Self.allowedWords + names + [launch.workspaceFolderName, launch.workspaceFolder.deletingLastPathComponent().lastPathComponent]
    }

    // MARK: - 集める

    /// スナップショットの文言と、どこにあったか
    private struct Text {
        let string: String
        let place: String
    }

    /// `element` とその子孫の、ラベル、題、値、プレースホルダ。テキストビューの値（本文）と `skipping` の題の項目の
    /// 子孫は集めない。識別子が `skippingIdentifiers` にある要素（ファイルの中身やパスなどのデータ）は、自分も子孫も集めない
    @MainActor
    private func texts(in element: XCUIElement, skipping skipped: Set<String> = [], skippingIdentifiers skippedIdentifiers: Set<String> = []) throws -> [Text] {
        try Self.texts(in: element.snapshot(), path: "", skipping: skipped, skippingIdentifiers: skippedIdentifiers)
    }

    @MainActor
    private static func texts(
        in snapshot: XCUIElementSnapshot, path: String, skipping skipped: Set<String>, skippingIdentifiers skippedIdentifiers: Set<String> = []
    ) -> [Text] {
        guard !skippedIdentifiers.contains(snapshot.identifier) else { return [] }
        let place = path + "/" + describe(snapshot)
        var strings = [snapshot.label, snapshot.title, snapshot.placeholderValue ?? ""]
        if snapshot.elementType != .textView, let value = snapshot.value as? String {
            strings.append(value)
        }
        let own = strings.filter { !$0.isEmpty }.map { Text(string: $0, place: place) }
        if skipped.contains(snapshot.title) || skipped.contains(snapshot.label) {
            return own
        }
        return own + snapshot.children.flatMap { texts(in: $0, path: place, skipping: skipped, skippingIdentifiers: skippedIdentifiers) }
    }

    @MainActor
    private static func describe(_ snapshot: XCUIElementSnapshot) -> String {
        let name = [snapshot.identifier, snapshot.title, snapshot.label].first { !$0.isEmpty } ?? ""
        return "\(snapshot.elementType.rawValue):\(name)"
    }

    /// 許した語を除いた後に、英字が 2 文字以上続く部分が残る文言
    private static func untranslated(_ texts: [Text], allowing allowed: [String]) -> [Text] {
        let words = allowed.sorted { $0.count > $1.count }
        return texts.filter { text in
            var rest = text.string
            for word in words {
                rest = rest.replacingOccurrences(of: word, with: " ")
            }
            return rest.range(of: "[A-Za-z]{2,}", options: .regularExpression) != nil
        }
    }

    /// 訳していない文言がないことを確かめる。見つかったら、場所と一緒に失敗として報告する
    @MainActor
    private func assertTranslated(_ texts: [Text], screen: String, allowing allowed: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(texts.isEmpty, "\(screen): 文言を集められなかった", file: file, line: line)
        let found = Self.untranslated(texts, allowing: allowed)
        let listing = found.map { "「\($0.string)」 at \($0.place)" }.joined(separator: "\n")
        XCTAssertTrue(found.isEmpty, "\(screen) に訳していない文言がある:\n\(listing)", file: file, line: line)
    }

    // MARK: - 画面ごとの手順

    /// メニューバーの各メニュー（Apple メニューを除く）と、そのサブメニュー（「サービス」を除く）の文言
    @MainActor
    private func menuBarTexts(of app: XCUIApplication) throws -> [Text] {
        var collected: [Text] = []
        let barItems = app.menuBars.firstMatch.menuBarItems
        for index in 0..<barItems.count {
            let barItem = barItems.element(boundBy: index)
            guard barItem.title != "Apple" else { continue }
            barItem.click()
            let menu = barItem.menus.firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5), "メニュー \(barItem.title) が開かない")
            collected += try texts(in: barItem, skipping: ["サービス"])
            // サブメニューは開いたときに中身が出るので、項目にポインタを乗せて開く
            let items = menu.children(matching: .menuItem)
            for itemIndex in 0..<items.count {
                let item = items.element(boundBy: itemIndex)
                guard item.title != "サービス", item.isEnabled, item.menus.count > 0 else { continue }
                item.hover()
                let submenu = item.menus.firstMatch
                if submenu.waitForExistence(timeout: 2) {
                    collected += try texts(in: submenu)
                }
            }
            app.typeKey(.escape, modifierFlags: [])
            app.typeKey(.escape, modifierFlags: [])
        }
        return collected
    }

    // MARK: - テスト

    /// ウェルカムウィンドウ
    @MainActor
    func testWelcomeWindowIsTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch, opening: [])
        app.launch()
        let welcome = UITestLaunch.welcomeWindow(of: app)
        XCTAssertTrue(welcome.waitForExistence(timeout: 10))

        assertTranslated(try texts(in: welcome), screen: "ウェルカムウィンドウ", allowing: allowedWords(for: launch))
    }

    /// ワークスペースのウィンドウ: メニューバーの各メニュー、ツールバー、ツリーのコンテキストメニュー、タブ
    @MainActor
    func testWorkspaceWindowAndMenusAreTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch)
        let window = launchWindow(app)
        let allowed = allowedWords(for: launch)

        // 固定のタブとプレビューのタブを開き、固定のタブに未保存の変更を作る
        let outline = window.outlines.element(identifiedBy: Self.outlineIdentifier)
        let alpha = outline.descendant(identifiedBy: "alpha.txt")
        XCTAssertTrue(alpha.waitForExistence(timeout: 5))
        alpha.doubleClick()
        let editor = window.textViews.element(identifiedBy: Self.textViewIdentifier)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        app.typeText("x")
        let beta = outline.descendant(identifiedBy: "beta.txt")
        beta.click()
        let tabBar = window.descendant(identifiedBy: Self.tabBarIdentifier)
        XCTAssertTrue(tabBar.descendant(identifiedBy: "editor-tab:beta.txt").waitForExistence(timeout: 5))

        assertTranslated(try texts(in: window), screen: "ワークスペースのウィンドウ", allowing: allowed)
        assertTranslated(try texts(in: tabBar), screen: "タブバー", allowing: allowed)
        let toolbar = window.toolbars.firstMatch
        XCTAssertTrue(toolbar.exists)
        assertTranslated(try texts(in: toolbar), screen: "ツールバー", allowing: allowed)

        // ツリーのコンテキストメニュー（ファイルの行と、行のないところ）
        alpha.rightClick()
        let contextMenu = window.menus.firstMatch
        XCTAssertTrue(contextMenu.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: contextMenu), screen: "ツリーのコンテキストメニュー", allowing: allowed)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(contextMenu.waitForNonExistence(timeout: 5))

        // メニューバー
        assertTranslated(try menuBarTexts(of: app), screen: "メニューバー", allowing: allowed)
    }

    /// 設定ウィンドウの 5 つのペイン（一般、エディタ、差分、Git、エージェント。差分と Git は T52、T53、エージェントは T75）
    @MainActor
    func testSettingsPanesAreTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch)
        _ = launchWindow(app)
        let allowed = allowedWords(for: launch) + Self.gitWords

        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.element(identifiedBy: Self.settingsWindowIdentifier)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let panes = settings.toolbars.buttons
        XCTAssertEqual(panes.count, 5)
        for index in 0..<panes.count {
            let pane = panes.element(boundBy: index)
            pane.click()
            XCTAssertTrue(waitUntil { settings.title == pane.title || settings.title == pane.label })
            // Git のペインの見つけた git のパスと版はデータなので除く
            let texts = try texts(in: settings, skippingIdentifiers: [Self.gitStatusIdentifier])
            assertTranslated(texts, screen: "設定（\(pane.label)）", allowing: allowed)
        }
        // タブ幅の欄とステッパーの名前は 1 度だけ読む（題とアクセシビリティのラベルを重ねない）
        let editorPane = panes.element(boundBy: 1)
        editorPane.click()
        XCTAssertTrue(waitUntil { settings.title == editorPane.title || settings.title == editorPane.label })
        XCTAssertEqual(settings.textFields.element(identifiedBy: "settings-tab-width").label, "タブ幅")
        XCTAssertEqual(settings.steppers.element(identifiedBy: "settings-tab-width-stepper").label, "タブ幅")
    }

    /// 信頼確認のシートと、制限モードの表示
    @MainActor
    func testTrustPromptAndRestrictedModeAreTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch, trusting: false)
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let allowed = allowedWords(for: launch)

        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: sheet), screen: "信頼確認のシート", allowing: allowed)

        sheet.buttons.element(identifiedBy: "trust-prompt-restricted-mode").click()
        let indicator = app.buttons.element(identifiedBy: Self.restrictedModeIndicatorIdentifier)
        XCTAssertTrue(indicator.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: indicator), screen: "制限モードの表示", allowing: allowed)
    }

    /// クイックオープン
    @MainActor
    func testQuickOpenIsTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch)
        _ = launchWindow(app)
        let allowed = allowedWords(for: launch)

        app.typeKey("o", modifierFlags: [.command, .shift])
        let panel = app.descendant(identifiedBy: Self.quickOpenPanelIdentifier)
        XCTAssertTrue(app.descendant(identifiedBy: Self.quickOpenFieldIdentifier).waitForExistence(timeout: 5))
        // 空のときの表示
        assertTranslated(try texts(in: panel), screen: "クイックオープン（空）", allowing: allowed)
        // 候補が出たときの表示（打った「a」は 1 文字なので、英字の判定に掛からない）
        app.typeText("a")
        XCTAssertTrue(app.descendant(identifiedBy: "quick-open-result:alpha.txt").waitForExistence(timeout: 10))
        assertTranslated(try texts(in: panel), screen: "クイックオープン（候補）", allowing: allowed)
        app.typeKey(.escape, modifierFlags: [])
    }

    /// 外部変更のバナー（衝突、ディスク上にない）と、そのときのタブ
    @MainActor
    func testExternalChangeBannersAreTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch)
        let window = launchWindow(app)
        let allowed = allowedWords(for: launch)
        let outline = window.outlines.element(identifiedBy: Self.outlineIdentifier)
        let editor = window.textViews.element(identifiedBy: Self.textViewIdentifier)

        // 衝突: 編集中に外で書き換える
        let alpha = outline.descendant(identifiedBy: "alpha.txt")
        XCTAssertTrue(alpha.waitForExistence(timeout: 5))
        alpha.doubleClick()
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        app.typeText("x")
        try Data("changed\n".utf8).write(to: launch.workspaceFolder.appending(path: "alpha.txt", directoryHint: .notDirectory))
        let conflict = window.descendant(identifiedBy: Self.conflictBannerIdentifier)
        XCTAssertTrue(conflict.waitForExistence(timeout: Self.watchTimeout))
        assertTranslated(try texts(in: conflict), screen: "衝突のバナー", allowing: allowed)

        // ディスク上にない: 開いているファイルを外で削除する
        let beta = outline.descendant(identifiedBy: "beta.txt")
        beta.doubleClick()
        let betaTab = window.descendant(identifiedBy: Self.tabBarIdentifier).descendant(identifiedBy: "editor-tab:beta.txt")
        XCTAssertTrue(betaTab.waitForExistence(timeout: 5))
        try FileManager.default.removeItem(at: launch.workspaceFolder.appending(path: "beta.txt", directoryHint: .notDirectory))
        let missing = window.descendant(identifiedBy: Self.missingBannerIdentifier)
        XCTAssertTrue(missing.waitForExistence(timeout: Self.watchTimeout))
        assertTranslated(try texts(in: missing), screen: "ディスク上にないのバナー", allowing: allowed)
        assertTranslated(try texts(in: window.descendant(identifiedBy: Self.tabBarIdentifier)), screen: "タブバー（衝突とディスク上にない）", allowing: allowed)
    }

    // MARK: - Git の画面（T53）

    /// 日本語の中身でファイルを書き、開くためのフォルダをリポジトリにして最初のコミットに入れる。ファイル名は
    /// `fixtureFiles` と同じ（中身は英字を含まない。差分の表に本文が出るため）
    @MainActor
    private func makeRepository(_ launch: UITestLaunch) throws {
        let folder = launch.workspaceFolder
        for file in Self.fixtureFiles {
            try Data("一行目\n二行目\n".utf8).write(to: folder.appending(path: file))
        }
        try UITestGit.run(["init", "--quiet", "--initial-branch=main"], in: folder)
        try UITestGit.run(["add", "--all"], in: folder)
        try UITestGit.run(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-m", "最初"], in: folder)
    }

    /// git の設定を読まない起動引数を足す
    @MainActor
    private func isolateGitConfig(_ app: XCUIApplication) {
        app.launchArguments += ["-MiketaIsolateGitConfig", "YES"]
    }

    /// 「変更」ナビゲータ（一覧、コンテキストメニュー、コミットの入力欄）、ブランチピッカー、差分のタブと比較対象のメニュー
    @MainActor
    func testSourceControlScreensAreTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch)
        isolateGitConfig(app)
        try makeRepository(launch)
        let folder = launch.workspaceFolder
        // ステージ済みと未ステージの両方、未ステージだけ、未追跡の変更を作る
        try Data("一行目\n変えた行\n".utf8).write(to: folder.appending(path: "alpha.txt"))
        try UITestGit.run(["add", "alpha.txt"], in: folder)
        try Data("一行目\n変えた行\n三行目\n".utf8).write(to: folder.appending(path: "alpha.txt"))
        try Data("一行目\n".utf8).write(to: folder.appending(path: "beta.txt"))
        try Data("新しい\n".utf8).write(to: folder.appending(path: "gamma.txt"))
        try UITestGit.run(["branch", "topic"], in: folder)
        let window = launchWindow(app)
        let allowed = allowedWords(for: launch) + Self.gitWords + ["gamma.txt"]

        // 「変更」ナビゲータ（⌘2）とコミットの入力欄
        app.typeKey("2", modifierFlags: .command)
        let list = window.outlines.element(identifiedBy: Self.changesListIdentifier)
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        let row = list.descendant(identifiedBy: "change-unstaged-alpha.txt")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(list.descendant(identifiedBy: "change-untracked-gamma.txt").waitForExistence(timeout: 10))
        XCTAssertTrue(window.textFields.element(identifiedBy: Self.commitSubjectIdentifier).waitForExistence(timeout: 10))
        assertTranslated(try texts(in: window), screen: "「変更」ナビゲータとコミットの入力欄", allowing: allowed)

        // 一覧のコンテキストメニュー
        row.rightClick()
        let contextMenu = window.menus.firstMatch
        XCTAssertTrue(contextMenu.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: contextMenu), screen: "「変更」ナビゲータのコンテキストメニュー", allowing: allowed)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(contextMenu.waitForNonExistence(timeout: 5))

        // ブランチピッカーのメニュー（ブランチの一覧と「新しいブランチ…」）
        let picker = window.descendant(identifiedBy: Self.branchPickerIdentifier)
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.click()
        XCTAssertTrue(picker.menuItems.firstMatch.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: picker), screen: "ブランチピッカー", allowing: allowed)
        app.typeKey(.escape, modifierFlags: [])

        // 差分のタブ（ハンク見出しのボタン、比較対象のポップアップボタンとそのメニュー）
        row.doubleClick()
        XCTAssertTrue(window.tables.element(identifiedBy: Self.diffTableIdentifier).waitForExistence(timeout: 10))
        XCTAssertTrue(window.descendant(identifiedBy: "diff-hunk-stage").waitForExistence(timeout: 10))
        assertTranslated(try texts(in: window), screen: "差分のタブ", allowing: allowed)
        let comparison = window.popUpButtons.element(identifiedBy: Self.diffComparisonIdentifier)
        comparison.click()
        XCTAssertTrue(comparison.menuItems.firstMatch.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: comparison), screen: "差分の比較対象のメニュー", allowing: allowed)
        app.typeKey(.escape, modifierFlags: [])
    }

    /// 進行中の操作（競合したマージ）のバナーと、そのときの「ソース管理」のメニュー
    @MainActor
    func testOperationBannerIsTranslated() throws {
        let launch = try UITestLaunch(for: self)
        let app = try makeApplication(launch)
        isolateGitConfig(app)
        try makeRepository(launch)
        let folder = launch.workspaceFolder
        let file = folder.appending(path: "alpha.txt")
        let commit = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--quiet", "-am"]
        try UITestGit.run(["switch", "--quiet", "--create", "topic"], in: folder)
        try Data("話題の行\n".utf8).write(to: file)
        try UITestGit.run(commit + ["話題"], in: folder)
        try UITestGit.run(["switch", "--quiet", "main"], in: folder)
        try Data("本線の行\n".utf8).write(to: file)
        try UITestGit.run(commit + ["本線"], in: folder)
        try UITestGit.run(["merge", "--no-edit", "topic"], in: folder, expectingSuccess: false)
        let window = launchWindow(app)
        let allowed = allowedWords(for: launch) + Self.gitWords

        let banner = window.descendant(identifiedBy: Self.operationBannerIdentifier)
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        assertTranslated(try texts(in: banner), screen: "進行中の操作のバナー", allowing: allowed)

        let sourceControl = app.menuBars.menuBarItems["ソース管理"]
        XCTAssertTrue(sourceControl.exists)
        sourceControl.click()
        XCTAssertTrue(sourceControl.menus.firstMatch.waitForExistence(timeout: 5))
        assertTranslated(try texts(in: sourceControl), screen: "マージ中の「ソース管理」のメニュー", allowing: allowed)
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: - 補助

    /// `condition` が真になるまで待つ
    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// 判定の手順そのもの（アプリは起動しない）
    func testDetectorFlagsEnglishAndAllowsKnownWords() {
        let texts = ["開く", "Open", "alpha.txt を開く", "改行コード（LF 3、CRLF 1）", "UTF-8", "Close タブ", "a"]
            .map { Text(string: $0, place: "") }
        let found = Self.untranslated(texts, allowing: Self.allowedWords + ["alpha.txt"])
        XCTAssertEqual(found.map(\.string), ["Open", "Close タブ"])
    }
}
