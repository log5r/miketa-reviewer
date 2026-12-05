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

    /// 権限要求を出し、応答を受けたら応答を続ける筋書き（T67）
    private static let permissionScenario = """
    [
      {"expect": "control_request:initialize"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "system", "subtype": "init", "session_id": "fake-session", "permissionMode": "default", "slash_commands": []}},
      {"expect": "user"},
      {"send": {"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "swift test", "description": "Run the tests"}, "tool_use_id": "toolu_1"}}},
      {"expect": "control_response"},
      {"send": {"type": "stream_event", "api_message_id": "msg_1", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Done with the tests."}}}},
      {"send": {"type": "result", "subtype": "success", "is_error": false, "result": "Done with the tests.", "session_id": "fake-session"}}
    ]
    """

    /// 編集の提案（Edit）の権限要求を出し、許可を受けたらファイルを書き換えて応答を続ける筋書き（T68）。
    /// `$FILE` は開くフォルダのファイルの絶対パスに置き換える
    private static let editProposalScenario = """
    [
      {"expect": "control_request:initialize"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "system", "subtype": "init", "session_id": "fake-session", "permissionMode": "default", "slash_commands": []}},
      {"expect": "user"},
      {"send": {"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "Edit", "input": {"file_path": "$FILE", "old_string": "text", "new_string": "edited", "replace_all": false}, "tool_use_id": "toolu_1"}}},
      {"expect": "control_response"},
      {"write": {"path": "$FILE", "content": "edited\n"}},
      {"send": {"type": "stream_event", "api_message_id": "msg_1", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Edited the file."}}}},
      {"send": {"type": "result", "subtype": "success", "is_error": false, "result": "Edited the file.", "session_id": "fake-session"}}
    ]
    """

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 編集の提案の差分を開いて承認すると、CLI に許可が届き、ファイルが書き換わる。提案のタブは閉じる（T68。AG-07）
    @MainActor
    func testApprovingAnEditProposalFromItsDiffTab() throws {
        let launch = try UITestLaunch(for: self)
        try launch.createItem("notes.txt")
        let file = launch.resolvedWorkspacePath + "/notes.txt"
        launch.agentScenario = Self.editProposalScenario.replacingOccurrences(of: "$FILE", with: file)
        let (app, window) = try startAndSend("Edit the notes", launch: launch)
        let showDiff = window.buttons.element(identifiedBy: "agent-permission-show-diff")
        XCTAssertTrue(showDiff.waitForExistence(timeout: 10))
        showDiff.click()

        let tab = window.descendants(matching: .any).element(identifiedBy: "editor-proposal-tab:notes.txt")
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        let approve = window.buttons.element(identifiedBy: "diff-proposal-approve")
        XCTAssertTrue(approve.waitForExistence(timeout: 5))
        approve.click()

        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertEqual(reply.value as? String, "Edited the file.")
        XCTAssertEqual(try permissionAnswer(in: launch)?["behavior"] as? String, "allow")
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "edited\n")
        XCTAssertFalse(tab.exists)
        XCTAssertTrue(app.state == .runningForeground)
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

    /// 権限要求の行の「今回だけ許可」を押すと、CLI に許可が届き、ターンが続く（T67。AG-06）
    @MainActor
    func testAllowingAPermissionRequestContinuesTheTurn() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.permissionScenario
        let (app, window) = try startAndSend("Run the tests", launch: launch)
        let allow = window.buttons.element(identifiedBy: "agent-permission-allow-once")
        XCTAssertTrue(allow.waitForExistence(timeout: 10))
        XCTAssertTrue(window.textViews.element(identifiedBy: "agent-row-permission").exists)
        allow.click()

        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertEqual(reply.value as? String, "Done with the tests.")
        XCTAssertFalse(allow.exists)
        XCTAssertEqual(try permissionAnswer(in: launch)?["behavior"] as? String, "allow")
        XCTAssertTrue(app.state == .runningForeground)
    }

    /// 「拒否…」で理由を書いて拒否すると、その理由が CLI に届く（T67。AG-06）
    @MainActor
    func testDenyingWithAReasonSendsTheReason() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.permissionScenario
        let (app, window) = try startAndSend("Run the tests", launch: launch)
        let deny = window.buttons.element(identifiedBy: "agent-permission-deny")
        XCTAssertTrue(deny.waitForExistence(timeout: 10))
        deny.click()

        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        let field = sheet.textFields.element(identifiedBy: "agent-deny-reason-field")
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("Run only the fast tests")
        sheet.buttons["Deny"].click()

        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let answer = try XCTUnwrap(try permissionAnswer(in: launch))
        XCTAssertEqual(answer["behavior"] as? String, "deny")
        XCTAssertEqual(answer["message"] as? String, "Run only the fast tests")
        XCTAssertTrue(app.state == .runningForeground)
    }

    /// 新しいセッションを始めて本文を送る
    @MainActor
    private func startAndSend(_ text: String, launch: UITestLaunch) throws -> (XCUIApplication, XCUIElement) {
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
        field.typeText(text)
        send.click()
        return (app, window)
    }

    /// 偽の CLI が受け取った権限要求への応答（`control_response` の `response.response`）
    @MainActor
    private func permissionAnswer(in launch: UITestLaunch) throws -> [String: Any]? {
        for line in launch.receivedAgentLines where line["type"] as? String == "control_response" {
            let response = line["response"] as? [String: Any]
            if response?["request_id"] as? String == "perm-1" {
                return response?["response"] as? [String: Any]
            }
        }
        return nil
    }
}

private extension XCUIElement {
    /// 有効になるまで待つ
    func waitForEnabled(timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
