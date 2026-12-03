import XCTest

/// 信頼確認と制限モード（WS-07、NFR-11。設計書 2.2）。
///
/// ほかの UI テストは `UITestLaunch` の既定で信頼確認を省く。ここでは省かずに起動し、記録は
/// `-MiketaStateDirectory` の一時ディレクトリの `trust.json` に書かれる。ボタンは識別子で探す（言語に依存しない）。
final class WorkspaceTrustUITests: XCTestCase {
    /// アプリの `WorkspaceTrustAlert.ButtonIdentifier`
    private enum Button {
        static let restrictedMode = "trust-prompt-restricted-mode"
        static let trust = "trust-prompt-trust"
        static let confirmTrust = "trust-confirmation-trust"
    }

    /// アプリの `WorkspaceToolbar.restrictedModeAccessibilityIdentifier`
    private static let restrictedModeIndicator = "toolbar-restricted-mode"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 信頼確認を省かずに、英語で起動する。ワークスペースのウィンドウを返す。
    @MainActor
    private func launch(_ app: XCUIApplication) -> XCUIElement {
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        return window
    }

    @MainActor
    private func makeUntrustedApplication(_ launch: UITestLaunch) -> XCUIApplication {
        let app = launch.makeApplication(trustingWorkspaces: false)
        app.launchArguments += ["-AppleLanguages", "(en)"]
        return app
    }

    /// 初めて開くときの確認のシート
    @MainActor
    private func trustPrompt(in window: XCUIElement) -> XCUIElement {
        window.sheets.firstMatch
    }

    /// 制限モードの表示
    @MainActor
    private func restrictedModeIndicator(in app: XCUIApplication) -> XCUIElement {
        app.buttons.element(identifiedBy: Self.restrictedModeIndicator)
    }

    /// 初めて開くと、制限モードで開くか信頼するかを選ぶ確認がウィンドウのシートで出る。
    @MainActor
    func testFirstOpenAsksWhetherToTrustFolder() throws {
        let launch = try UITestLaunch(for: self)
        let app = makeUntrustedApplication(launch)
        let window = self.launch(app)

        let sheet = trustPrompt(in: window)
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "The trust prompt should appear for a folder opened for the first time")
        XCTAssertTrue(sheet.buttons.element(identifiedBy: Button.restrictedMode).exists)
        XCTAssertTrue(sheet.buttons.element(identifiedBy: Button.trust).exists)
        let name = launch.workspaceFolderName
        let title = sheet.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", name, name)).firstMatch
        XCTAssertTrue(title.exists, "The prompt should name the folder")
    }

    /// 信頼すると記録され、次に開いたときは確認が出ず、制限モードの表示も出ない。
    @MainActor
    func testTrustedFolderIsNotAskedAgain() throws {
        let launch = try UITestLaunch(for: self)
        let app = makeUntrustedApplication(launch)
        var window = self.launch(app)
        let sheet = trustPrompt(in: window)
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        sheet.buttons.element(identifiedBy: Button.trust).click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertFalse(restrictedModeIndicator(in: app).exists)
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        XCTAssertTrue(FileManager.default.fileExists(atPath: launch.trustRecordsFile.path(percentEncoded: false)),
                      "The decision should be recorded in the state directory given by the launch argument")

        window = self.launch(app)
        XCTAssertFalse(trustPrompt(in: window).waitForExistence(timeout: 2), "A trusted folder should not be asked again")
        XCTAssertFalse(restrictedModeIndicator(in: app).exists)
    }

    /// 制限モードを選ぶと、ツールバーに制限モードの表示が出る。
    @MainActor
    func testChoosingRestrictedModeShowsIndicator() throws {
        let launch = try UITestLaunch(for: self)
        let app = makeUntrustedApplication(launch)
        let window = self.launch(app)
        let sheet = trustPrompt(in: window)
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))

        sheet.buttons.element(identifiedBy: Button.restrictedMode).click()

        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        let indicator = restrictedModeIndicator(in: app)
        XCTAssertTrue(indicator.waitForExistence(timeout: 5))
        // ボタンにはアクセシビリティのラベルを付けているので、XCUITest では名前が `title` でなく `label` に出る
        // （VoiceOver が読む名前。ボタンの文字が見えていることはスクリーンショットで確かめた）
        XCTAssertEqual(indicator.label, "Restricted Mode")
    }

    /// 制限モードの表示から信頼済みに切り替えると（確認のシートで信頼する）、表示が消える。
    @MainActor
    func testTrustingFromIndicatorHidesIt() throws {
        let launch = try UITestLaunch(for: self)
        let app = makeUntrustedApplication(launch)
        let window = self.launch(app)
        let sheet = trustPrompt(in: window)
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons.element(identifiedBy: Button.restrictedMode).click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        let indicator = restrictedModeIndicator(in: app)
        XCTAssertTrue(indicator.waitForExistence(timeout: 5))

        indicator.click()
        let confirmation = window.sheets.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons.element(identifiedBy: Button.confirmTrust).click()

        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(indicator.waitForNonExistence(timeout: 5), "The Restricted Mode indicator should disappear after trusting")
    }

    /// DEBUG の起動引数（`UITestLaunch` の既定）では、確認を出さずに信頼済みとして開き、記録も書かない。
    @MainActor
    func testLaunchArgumentSkipsTrustPrompt() throws {
        let launch = try UITestLaunch(for: self)
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        let window = self.launch(app)

        XCTAssertFalse(trustPrompt(in: window).waitForExistence(timeout: 2))
        XCTAssertFalse(restrictedModeIndicator(in: app).exists)
        XCTAssertFalse(FileManager.default.fileExists(atPath: launch.trustRecordsFile.path(percentEncoded: false)))
    }
}
