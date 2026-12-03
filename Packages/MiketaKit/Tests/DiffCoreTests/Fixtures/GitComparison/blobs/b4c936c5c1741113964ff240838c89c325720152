import AppKit
import XCTest

/// ツリーからのファイル操作（T14、T15。仕様 FT-02、FT-06、NFR-06。設計書 2.5）。
///
/// 行はアプリが相対パスを識別子にしている（行の名前の文字の accessibilityIdentifier）。要素の種類に頼らず、
/// アウトラインの子孫から識別子で探す。名前の編集欄は探さず、編集が始まると最初の応答者になる欄にそのまま打つ。
/// 既定の名前（「untitled file」）を英語で確かめるので、英語で起動する。
/// ゴミ箱に入れた項目は、`-MiketaTrashDirectory` でテストの一時ディレクトリに移させる（ユーザーのゴミ箱に残さない。設計書 10.2）
/// コピー＆ペーストは、`-MiketaPasteboardName` のテストごとのペーストボードを使う（ユーザーのクリップボードに触れない）
final class FileOperationsUITests: XCTestCase {
    /// アプリの `FileNavigatorViewController.outlineAccessibilityIdentifier`
    private static let outlineIdentifier = "file-tree"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// ゴミ箱の代わりのディレクトリ（テストの一時ディレクトリの中。終わりに一緒に消える）
    @MainActor
    private func trashDirectory(_ launch: UITestLaunch) -> URL {
        launch.rootDirectory.appending(path: "Trash", directoryHint: .isDirectory)
    }

    @MainActor
    private func makeApplication(_ launch: UITestLaunch) -> XCUIApplication {
        let app = launch.makeApplication()
        app.launchArguments += [
            "-AppleLanguages", "(en)",
            "-MiketaTrashDirectory", trashDirectory(launch).path(percentEncoded: false),
        ]
        return app
    }

    /// 起動して、ファイルツリーのアウトラインを返す
    @MainActor
    private func launchTree(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let outline = window.outlines[Self.outlineIdentifier]
        XCTAssertTrue(outline.waitForExistence(timeout: 5))
        return outline
    }

    /// 相対パスの行。識別子だけで比べる（`matching(identifier:)` は値やラベルにも当たるので、「Lib/a.txt」の行も
    /// 名前の「a.txt」で見つかってしまう）
    @MainActor
    private func row(_ path: String, in outline: XCUIElement) -> XCUIElement {
        outline.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", path)).firstMatch
    }

    /// 開くためのフォルダに `relative` があるか
    @MainActor
    private func exists(_ relative: String, in launch: UITestLaunch) -> Bool {
        FileManager.default.fileExists(atPath: launch.workspaceFolder.appending(path: relative).path(percentEncoded: false))
    }

    /// 新規ファイル（⌘N）は既定の名前で作られ、名前の編集が始まる。名前を打って Return で確定すると、その名前の行がツリーに出る
    @MainActor
    func testNewFileWithTypedNameAppearsInTree() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("README.md")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        let readme = row("README.md", in: outline)
        XCTAssertTrue(readme.waitForExistence(timeout: 5))
        // ツリーを最初の応答者にする（選んだファイルの親、つまりルートに作る）
        readme.click()

        app.typeKey("n", modifierFlags: .command)

        // 既定の名前の行が監視から届くと、その行で名前の編集が始まる（名前の全体を選んでいる）
        XCTAssertTrue(row("untitled file", in: outline).waitForExistence(timeout: 5))
        app.typeText("hello.txt")
        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(row("hello.txt", in: outline).waitForExistence(timeout: 5))
        XCTAssertTrue(row("untitled file", in: outline).waitForNonExistence(timeout: 5))
        XCTAssertTrue(exists("hello.txt", in: launch))
    }

    /// ツリーで Return を押すと名前の編集が始まり（拡張子の前を選ぶ）、打った名前を Return で確定すると名前が変わる
    @MainActor
    func testReturnRenamesItem() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("a.txt")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        let original = row("a.txt", in: outline)
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        original.click()

        app.typeKey(.return, modifierFlags: [])
        // 「a」だけを選んでいるので、打つと拡張子は残る
        app.typeText("b")
        app.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(row("b.txt", in: outline).waitForExistence(timeout: 5))
        XCTAssertTrue(original.waitForNonExistence(timeout: 5))
        XCTAssertTrue(exists("b.txt", in: launch))
        XCTAssertFalse(exists("a.txt", in: launch))
    }

    /// ⌘⌫ でゴミ箱に入れると、確認を出さずに行が消える（未保存の変更がある文書にかからないとき。NFR-06）
    @MainActor
    func testMoveToTrashRemovesRowWithoutConfirmation() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("a.txt")
        try launch.createItem("b.txt")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        let target = row("a.txt", in: outline)
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.click()

        app.typeKey(.delete, modifierFlags: .command)

        XCTAssertTrue(target.waitForNonExistence(timeout: 5))
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).firstMatch.sheets.count, 0)
        XCTAssertTrue(row("b.txt", in: outline).exists)
        XCTAssertFalse(exists("a.txt", in: launch))
        // ユーザーのゴミ箱でなく、起動引数のディレクトリに移っている
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: trashDirectory(launch).appending(path: "a.txt").path(percentEncoded: false)
        ))
    }

    // MARK: - 移動とコピー＆ペースト（T15。仕様 FT-02。設計書 2.5 の「移動とコピー＆ペースト」）

    /// ファイルの行をフォルダの行へドラッグすると、そのフォルダに移る。フォルダは展開し、移った行が中に出る
    @MainActor
    func testDraggingFileOntoFolderMovesIt() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("a.txt")
        try launch.createItem("Lib/")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        let file = row("a.txt", in: outline)
        let folder = row("Lib", in: outline)
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertTrue(folder.waitForExistence(timeout: 5))

        // 押してから少し待ってドラッグとして始めさせ、フォルダの上でも少し止めてドロップ先が決まってから離す（修飾キーなしは移動）
        file.click(forDuration: 0.5, thenDragTo: folder, withVelocity: .slow, thenHoldForDuration: 0.5)

        XCTAssertTrue(row("Lib/a.txt", in: outline).waitForExistence(timeout: 5))
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        XCTAssertEqual(UITestLaunch.workspaceWindows(of: app).firstMatch.sheets.count, 0)
        XCTAssertTrue(exists("Lib/a.txt", in: launch))
        XCTAssertFalse(exists("a.txt", in: launch))
    }

    /// ⌘C でファイル URL をペーストボードに書き、⌘V で貼る。同じフォルダに貼ると、上書きせず複製の名前でコピーする
    @MainActor
    func testCopyAndPasteDuplicatesFile() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("a.txt")
        try launch.createItem("Lib/")
        let app = makeApplication(launch)
        let outline = launchTree(app)
        let file = row("a.txt", in: outline)
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        file.click()

        app.typeKey("c", modifierFlags: .command)

        // アプリはテストごとのペーストボードに書く（ユーザーのクリップボードに触れない）
        let copied = launch.pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(copied?.map(\.lastPathComponent), ["a.txt"])

        // 選んでいるファイルの親（ルート）に貼る。同じ名前があるので「a copy.txt」になり、その行を選ぶ
        app.typeKey("v", modifierFlags: .command)

        let duplicate = row("a copy.txt", in: outline)
        XCTAssertTrue(duplicate.waitForExistence(timeout: 5))
        XCTAssertTrue(file.exists)
        XCTAssertTrue(exists("a copy.txt", in: launch))
        XCTAssertTrue(exists("a.txt", in: launch))
        XCTAssertEqual(
            try String(contentsOf: launch.workspaceFolder.appending(path: "a copy.txt"), encoding: .utf8),
            "text\n"
        )

        // フォルダを選んで貼ると、その中に同じ名前でコピーする
        row("Lib", in: outline).click()
        app.typeKey("v", modifierFlags: .command)

        XCTAssertTrue(row("Lib/a.txt", in: outline).waitForExistence(timeout: 5))
        XCTAssertTrue(exists("Lib/a.txt", in: launch))
        XCTAssertTrue(exists("a.txt", in: launch))
    }
}
