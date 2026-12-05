import XCTest

/// インスペクタの対話パネル（T64。AG-01、AG-02）。偽の CLI（`FakeAgentCLI`）で、ユーザーの `claude` を起動しない
final class AgentPanelUITests: XCTestCase {
    /// アプリの `AgentPanelViewController` などの識別子
    private static let panelIdentifier = "agent-panel"
    private static let messageFieldIdentifier = "agent-message-field"
    private static let sendButtonIdentifier = "agent-send-button"
    private static let userRowIdentifier = "agent-row-user"
    private static let agentRowIdentifier = "agent-row-agent"

    /// 1 ターンの応答を返す筋書き。パッケージの `Tests/AgentClaudeCodeTests/Fixtures/ui-test-scenario.json`
    /// と同じ内容（そちらは `FakeAgentCLITests` がプロバイダの経路で確かめる）。UI テストのランナーはサンドボックスの中で
    /// 動き、リポジトリのファイルを読めないので、ここに写す
    private static let scenario = """
    [
      {"expect": "control_request:initialize"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "system", "subtype": "init", "session_id": "fake-session", "permissionMode": "default", "slash_commands": []}},
      {"expect": "user"},
      {"send": {"type": "stream_event", "api_message_id": "msg_1", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Hello from the **fake agent**."}}}},
      {"send": {"type": "result", "subtype": "success", "is_error": false, "result": "Hello from the fake agent.", "session_id": "fake-session"}}
    ]
    """

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 新しいセッションを始めて本文を送ると、送った本文と応答（Markdown を整形したもの）がパネルに出る
    @MainActor
    func testNewSessionShowsTheReply() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.scenario
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        XCTAssertTrue(window.descendant(identifiedBy: Self.panelIdentifier).waitForExistence(timeout: 5))

        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()

        let field = window.textViews.element(identifiedBy: Self.messageFieldIdentifier)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let send = window.buttons.element(identifiedBy: Self.sendButtonIdentifier)
        XCTAssertTrue(send.waitForEnabled(timeout: 10))
        field.click()
        field.typeText("Say hello")
        send.click()

        let user = window.textViews.element(identifiedBy: Self.userRowIdentifier)
        XCTAssertTrue(user.waitForExistence(timeout: 10))
        XCTAssertEqual(user.value as? String, "Say hello")
        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertEqual(reply.value as? String, "Hello from the fake agent.")
    }
}

private extension XCUIElement {
    /// 有効になるまで待つ
    func waitForEnabled(timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
