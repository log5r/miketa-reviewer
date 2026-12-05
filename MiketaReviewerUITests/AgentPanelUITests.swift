import XCTest

/// インスペクタの対話パネル（T64。AG-01、AG-02）。偽の CLI（`FakeAgentCLI`）で、ユーザーの `claude` を起動しない
final class AgentPanelUITests: XCTestCase {
    /// アプリの `AgentPanelViewController` などの識別子
    private static let panelIdentifier = "agent-panel"
    private static let messageFieldIdentifier = "agent-message-field"
    private static let sendButtonIdentifier = "agent-send-button"
    private static let stopButtonIdentifier = "agent-stop-button"
    private static let userRowIdentifier = "agent-row-user"
    private static let agentRowIdentifier = "agent-row-agent"
    /// アプリの `CodeTextView.accessibilityIdentifierValue`
    private static let codeTextViewIdentifier = "code-text-view"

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

    /// 応答にファイルの参照（`Sources/main.swift:3`）を含む筋書き（T65）
    private static let referenceScenario = scenario.replacingOccurrences(
        of: #""text": "Hello from the **fake agent**.""#,
        with: #""text": "The entry point is in Sources/main.swift:3.""#
    )

    /// 応答の途中で止める筋書き（T66）。中断の要求を受けたら、中断で終わったターンの結果を返す
    private static let interruptScenario = """
    [
      {"expect": "control_request:initialize"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "system", "subtype": "init", "session_id": "fake-session", "permissionMode": "default", "slash_commands": []}},
      {"expect": "user"},
      {"send": {"type": "stream_event", "api_message_id": "msg_1", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Working on it"}}}},
      {"expect": "control_request:interrupt"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "result", "subtype": "error_during_execution", "is_error": true, "terminal_reason": "aborted_streaming", "session_id": "fake-session"}}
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

    /// 応答の中のファイルの参照を押すと、エディタでその行が開く（T65。AG-12）。
    /// 挿入位置は、押した後に打った文字がその行の先頭に入ることで確かめる
    @MainActor
    func testClickingAFileReferenceOpensTheLine() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.referenceScenario
        let source = launch.workspaceFolder.appending(path: "Sources/main.swift", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("// line 1\n// line 2\nprint(\"hello\")\n".utf8).write(to: source)
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))

        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()
        let field = window.textViews.element(identifiedBy: Self.messageFieldIdentifier)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let send = window.buttons.element(identifiedBy: Self.sendButtonIdentifier)
        XCTAssertTrue(send.waitForEnabled(timeout: 10))
        field.click()
        field.typeText("Where is the entry point?")
        send.click()

        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let link = reply.links.firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.click()

        let editor = window.textViews.element(identifiedBy: Self.codeTextViewIdentifier)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.typeText("X")
        let expected = "// line 1\n// line 2\nXprint(\"hello\")\n"
        let predicate = NSPredicate(format: "value == %@", expected)
        let changed = XCTNSPredicateExpectation(predicate: predicate, object: editor)
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 5), .completed)
    }

    /// `@` に続けて打つと補完の一覧が出て、選んだファイルが参照として CLI に届く（T66。AG-05、NAV-01）
    @MainActor
    func testMentionCompletionSendsAReference() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.scenario
        try launch.createItem("Sources/main.swift")
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))

        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()
        let field = window.textViews.element(identifiedBy: Self.messageFieldIdentifier)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let send = window.buttons.element(identifiedBy: Self.sendButtonIdentifier)
        XCTAssertTrue(send.waitForEnabled(timeout: 10))
        field.click()
        field.typeText("Explain @mai")
        // 補完の一覧（標準の補完のウインドウ）が出るのを待ち、最初の候補を Return で決める
        XCTAssertTrue(app.tables.staticTexts["Sources/main.swift"].waitForExistence(timeout: 5))
        field.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(field.value as? String, "Explain @Sources/main.swift ")
        send.click()

        let user = window.textViews.element(identifiedBy: Self.userRowIdentifier)
        XCTAssertTrue(user.waitForExistence(timeout: 10))
        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let message = try XCTUnwrap(launch.receivedAgentLines.first { $0["type"] as? String == "user" }?["message"] as? [String: Any])
        let blocks = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { $0["text"] as? String }, ["Explain ", "@Sources/main.swift"])
    }

    /// ターン中は送るボタンの代わりに停止のボタンが出て、押すと CLI に中断を送り、ターンが止まる（T66。AG-03）
    @MainActor
    func testStopEndsTheTurn() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.interruptScenario
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))

        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()
        let field = window.textViews.element(identifiedBy: Self.messageFieldIdentifier)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let send = window.buttons.element(identifiedBy: Self.sendButtonIdentifier)
        XCTAssertTrue(send.waitForEnabled(timeout: 10))
        field.click()
        field.typeText("Do something long")
        send.click()

        let stop = window.buttons.element(identifiedBy: Self.stopButtonIdentifier)
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        stop.click()

        // ターンが終わると、停止のボタンが消えて送るボタンが戻る
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        XCTAssertTrue(send.waitForEnabled(timeout: 10))
        XCTAssertFalse(stop.exists)
        XCTAssertTrue(launch.receivedAgentLines.contains {
            ($0["request"] as? [String: Any])?["subtype"] as? String == "interrupt"
        })
    }
}

private extension XCUIElement {
    /// 有効になるまで待つ
    func waitForEnabled(timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
