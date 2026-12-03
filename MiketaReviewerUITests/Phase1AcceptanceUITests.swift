import AppKit
import XCTest

/// フェーズ 1 の受け入れ（仕様 9 章の完了条件。計画 7.1）。
///
/// 「フォルダを開き、ツリーから開いたファイルを編集・保存でき、外部での変更がツリーとエディタに反映される」を、
/// 計画 7.1 の 2 の流れ（1〜9）のとおり 1 つのアプリの起動の中で確かめる。各段は前の段の状態を引き継ぐので、
/// 1 本のテストにし、段ごとに `XCTContext.runActivity` で名前を付ける（失敗したときに、テストの報告に段の名前が出る）。
///
/// ディスクの書き換えと削除はテストのランナーが一時ディレクトリの中で行い、アプリはワークスペースの監視で気づく。
/// バナーのボタンを英語の名前で探すので、英語で起動する。フォルダは Git リポジトリにしない。
final class Phase1AcceptanceUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"
    /// アプリの `EditorTabBarView.accessibilityIdentifierValue`
    private static let tabBarIdentifier = "editor-tab-bar"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let textViewIdentifier = "code-text-view"
    /// アプリの `EditorBannerKind.diskConflict.accessibilityIdentifier`
    private static let conflictBannerIdentifier = "disk-conflict-banner"
    /// アプリの `EditorBannerKind.missingOnDisk.accessibilityIdentifier`
    private static let missingBannerIdentifier = "missing-file-banner"
    /// 監視の変化が届くまでの待ち（FSEvents の遅れとまとめの間隔を含む。ほかの UI テストと同じ）
    private static let watchTimeout: TimeInterval = 10

    private static let readme = "# Example\n"
    private static let swiftSource = "let a = 1\nprint(a)\n"
    private static let crlfText = "one\r\ntwo\r\n"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testOpenEditSaveAndReflectExternalChanges() throws {
        // 1. 一時フォルダに README.md、src/a.swift（LF）、src/b.txt（CRLF）を作る（Git リポジトリにしない）
        let launch = try UITestLaunch(for: self)
        try write(Self.readme, to: "README.md", in: launch)
        try write(Self.swiftSource, to: "src/a.swift", in: launch)
        try write(Self.crlfText, to: "src/b.txt", in: launch)
        let bURL = fileURL("src/b.txt", in: launch)
        let cURL = fileURL("src/c.swift", in: launch)

        // 2. 起動引数でフォルダを開き、信頼済みとし、状態の保存先と UserDefaults を一時ディレクトリにし、
        //    最近のフォルダに記録しない（UITestLaunch。設計書 10.2）
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        let window = XCTContext.runActivity(named: "2. フォルダを開く") { _ in
            app.launch()
            let window = UITestLaunch.workspaceWindows(of: app).firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 10))
            XCTAssertEqual(window.title, launch.workspaceFolderName)
            XCTAssertTrue(outline(in: window).waitForExistence(timeout: 5))
            XCTAssertTrue(row("README.md", in: window).waitForExistence(timeout: 5))
            XCTAssertTrue(row("src", in: window).exists)
            // 信頼確認で止まっていない（シートが出ていない）
            XCTAssertFalse(window.sheets.firstMatch.exists)
            return window
        }
        let editor = window.textViews.element(identifiedBy: Self.textViewIdentifier)

        XCTContext.runActivity(named: "3. src を展開し、シングルクリックでプレビュータブに開く。次のシングルクリックで同じタブの中身が替わる") { _ in
            let folder = row("src", in: window)
            folder.click()
            app.typeKey(.rightArrow, modifierFlags: [])
            let a = row("src/a.swift", in: window)
            XCTAssertTrue(a.waitForExistence(timeout: 5))

            a.click()
            XCTAssertTrue(tab("src/a.swift", in: window).waitForExistence(timeout: 5))
            XCTAssertTrue(waitForValue(of: editor, toBe: Self.swiftSource))
            XCTAssertEqual(tabCount(in: window), 1)

            row("src/b.txt", in: window).click()
            XCTAssertTrue(tab("src/b.txt", in: window).waitForExistence(timeout: 5))
            XCTAssertTrue(waitForValue(of: editor, toBe: Self.crlfText))
            XCTAssertFalse(tab("src/a.swift", in: window).exists)
            XCTAssertEqual(tabCount(in: window), 1)
        }

        let saved = "one\r\ntwo\r\nthree\r\nfour"
        try XCTContext.runActivity(named: "4. b.txt に文字と改行を入力するとタブが固定になり、⌘S でディスクに CRLF のまま書かれる") { _ in
            editor.click()
            app.typeKey(.downArrow, modifierFlags: .command)
            app.typeText("three")
            app.typeKey(.return, modifierFlags: [])
            app.typeText("four")
            // 入力した改行も、文書の多数派の改行コード（CRLF）になる（ED-05）
            XCTAssertTrue(waitForValue(of: editor, toBe: saved))
            XCTAssertTrue(waitUntil { self.tab("src/b.txt", in: window).label == "b.txt, Edited" })

            app.typeKey("s", modifierFlags: .command)
            XCTAssertTrue(waitUntil { (try? Data(contentsOf: bURL)) == Data(saved.utf8) })
            let bytes = try Data(contentsOf: bURL)
            XCTAssertTrue(Self.allLineBreaksAreCRLF(bytes), "line breaks are not all CRLF: \(Array(bytes))")
            XCTAssertEqual(Self.crlfCount(bytes), 3)
            XCTAssertTrue(waitUntil { self.tab("src/b.txt", in: window).label == "b.txt" })

            // 固定のタブなので、次のシングルクリックは別のタブで開く（ED-10）
            row("README.md", in: window).click()
            XCTAssertTrue(tab("README.md", in: window).waitForExistence(timeout: 5))
            XCTAssertTrue(tab("src/b.txt", in: window).exists)
            XCTAssertEqual(tabCount(in: window), 2)
            tab("src/b.txt", in: window).click()
            XCTAssertTrue(waitUntilSelected(tab("src/b.txt", in: window)))
            XCTAssertTrue(waitForValue(of: editor, toBe: saved))
        }

        try XCTContext.runActivity(named: "5. テストのプロセスで src/c.swift を作ると、ツリーに出る") { _ in
            XCTAssertFalse(row("src/c.swift", in: window).exists)
            try write("let c = 3\n", to: "src/c.swift", in: launch)
            XCTAssertTrue(row("src/c.swift", in: window).waitForExistence(timeout: Self.watchTimeout))
        }

        let rewritten = "uno\r\ndos\r\n"
        try XCTContext.runActivity(named: "6. 未変更の b.txt を外で書き換えると、エディタが新しい内容になる") { _ in
            try Data(rewritten.utf8).write(to: bURL)
            XCTAssertTrue(waitForValue(of: editor, toBe: rewritten, timeout: Self.watchTimeout))
            XCTAssertFalse(banner(Self.conflictBannerIdentifier, in: window).exists)
            XCTAssertEqual(tab("src/b.txt", in: window).label, "b.txt")
        }

        try XCTContext.runActivity(named: "7. 編集中に外で書き換えるとバナーが出る。「ディスクの内容を読み込む」の後、⌘Z で自分の変更に戻る") { _ in
            let mine = rewritten + "X"
            editor.click()
            app.typeKey(.downArrow, modifierFlags: .command)
            app.typeText("X")
            XCTAssertTrue(waitForValue(of: editor, toBe: mine))

            let disk = "tres\r\n"
            try Data(disk.utf8).write(to: bURL)
            let conflict = banner(Self.conflictBannerIdentifier, in: window)
            XCTAssertTrue(conflict.waitForExistence(timeout: Self.watchTimeout))
            XCTAssertTrue(waitForValue(of: editor, toBe: mine))

            let load = conflict.buttons["Load Disk Version"]
            XCTAssertTrue(load.exists)
            load.click()
            XCTAssertTrue(waitForValue(of: editor, toBe: disk))
            XCTAssertTrue(waitUntil { !conflict.exists })

            app.typeKey("z", modifierFlags: .command)
            XCTAssertTrue(waitForValue(of: editor, toBe: mine))
            XCTAssertTrue(waitUntil { self.tab("src/b.txt", in: window).label == "b.txt, Edited" })
            // 読み込みもアンドゥもディスクには書かない
            XCTAssertEqual(try Data(contentsOf: bURL), Data(disk.utf8))
        }

        try XCTContext.runActivity(named: "8. テストのプロセスで src/c.swift を削除すると、ツリーから消える") { _ in
            let c = row("src/c.swift", in: window)
            XCTAssertTrue(c.exists)
            try FileManager.default.removeItem(at: cURL)
            XCTAssertTrue(waitUntil(timeout: Self.watchTimeout) { !c.exists })
            XCTAssertTrue(row("src/b.txt", in: window).exists)
        }

        try XCTContext.runActivity(named: "9. 開いている b.txt を外で削除すると、タブは閉じず、ディスク上にないことが出る") { _ in
            let tabCountBefore = tabCount(in: window)
            try FileManager.default.removeItem(at: bURL)
            XCTAssertTrue(banner(Self.missingBannerIdentifier, in: window).waitForExistence(timeout: Self.watchTimeout))
            let b = tab("src/b.txt", in: window)
            XCTAssertTrue(b.exists)
            // 未保存の変更（7 の ⌘Z で戻した自分の変更）は残っている
            XCTAssertTrue(waitUntil { b.label == "b.txt, Edited, Not on Disk" })
            XCTAssertEqual(tabCount(in: window), tabCountBefore)
            XCTAssertTrue(waitForValue(of: editor, toBe: rewritten + "X"))
            XCTAssertTrue(waitUntil(timeout: Self.watchTimeout) { !self.row("src/b.txt", in: window).exists })
        }
    }

    // MARK: - 補助

    @MainActor
    private func fileURL(_ relative: String, in launch: UITestLaunch) -> URL {
        launch.workspaceFolder.appending(path: relative, directoryHint: .notDirectory)
    }

    @MainActor
    private func write(_ contents: String, to relative: String, in launch: UITestLaunch) throws {
        let url = fileURL(relative, in: launch)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    @MainActor
    private func outline(in window: XCUIElement) -> XCUIElement {
        window.outlines.element(identifiedBy: Self.outlineIdentifier)
    }

    /// ツリーの相対パスの行
    @MainActor
    private func row(_ path: String, in window: XCUIElement) -> XCUIElement {
        outline(in: window).descendant(identifiedBy: path)
    }

    @MainActor
    private func tabBar(in window: XCUIElement) -> XCUIElement {
        window.descendant(identifiedBy: Self.tabBarIdentifier)
    }

    @MainActor
    private func tab(_ path: String, in window: XCUIElement) -> XCUIElement {
        tabBar(in: window).descendant(identifiedBy: "editor-tab:\(path)")
    }

    /// タブの数（XCUITest は `tabGroup` の中の `radioButton` を `.tab` として返す）
    @MainActor
    private func tabCount(in window: XCUIElement) -> Int {
        tabBar(in: window).tabs.count
    }

    @MainActor
    private func banner(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        window.descendant(identifiedBy: identifier)
    }

    /// タブが選択中になるまで待つ（値は数の 1）
    @MainActor
    private func waitUntilSelected(_ tab: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 1"), object: tab)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForValue(of element: XCUIElement, toBe expected: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// `condition` が真になるまで待つ
    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    /// すべての改行が CRLF か（LF の前に必ず CR があり、CR の後に必ず LF がある）
    private static func allLineBreaksAreCRLF(_ bytes: Data) -> Bool {
        let cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
        let array = Array(bytes)
        for (index, byte) in array.enumerated() {
            if byte == lf, index == 0 || array[index - 1] != cr { return false }
            if byte == cr, index + 1 >= array.count || array[index + 1] != lf { return false }
        }
        return true
    }

    private static func crlfCount(_ bytes: Data) -> Int {
        let array = Array(bytes)
        return zip(array, array.dropFirst()).filter { $0 == UInt8(ascii: "\r") && $1 == UInt8(ascii: "\n") }.count
    }
}
