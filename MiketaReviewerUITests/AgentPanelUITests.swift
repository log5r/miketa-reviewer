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

    /// 応答にファイルの参照（`Sources/main.swift:3`）を含む筋書き（T65）。リンクは要素の枠の中央を押すので、パネルの幅
    /// （240 ポイント）で折り返さない短い応答にする（折り返すと、枠の中央がリンクでない文字に当たる）
    private static let referenceScenario = scenario.replacingOccurrences(
        of: #""text": "Hello from the **fake agent**.""#,
        with: #""text": "See Sources/main.swift:3.""#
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
    /// `$FILE` は開くフォルダのファイルの絶対パスに置き換える。JSON の文字列の改行は `\\n` と書く（Swift の `\n` は
    /// 本物の改行になり、JSON として読めない。読めない筋書きでは偽の CLI が初期化に答えず、セッションが始まらない）
    private static let editProposalScenario = """
    [
      {"expect": "control_request:initialize"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "system", "subtype": "init", "session_id": "fake-session", "permissionMode": "default", "slash_commands": []}},
      {"expect": "user"},
      {"send": {"type": "control_request", "request_id": "perm-1", "request": {"subtype": "can_use_tool", "tool_name": "Edit", "input": {"file_path": "$FILE", "old_string": "text", "new_string": "edited", "replace_all": false}, "tool_use_id": "toolu_1"}}},
      {"expect": "control_response"},
      {"write": {"path": "$FILE", "content": "edited\\n"}},
      {"send": {"type": "stream_event", "api_message_id": "msg_1", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Edited the file."}}}},
      {"send": {"type": "result", "subtype": "success", "is_error": false, "result": "Edited the file.", "session_id": "fake-session"}}
    ]
    """

    /// ターンの間にファイルを書き換える筋書き（T70）
    private static let writingScenario = """
    [
      {"expect": "control_request:initialize"},
      {"send": {"type": "control_response", "response": {"subtype": "success", "request_id": "$request_id", "response": {}}}},
      {"send": {"type": "system", "subtype": "init", "session_id": "fake-session", "permissionMode": "default", "slash_commands": []}},
      {"expect": "user"},
      {"write": {"path": "notes.txt", "content": "changed by the agent\\n"}},
      {"send": {"type": "stream_event", "api_message_id": "msg_1", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Updated the notes."}}}},
      {"send": {"type": "result", "subtype": "success", "is_error": false, "result": "Updated the notes.", "session_id": "fake-session"}}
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

    /// ファイルを書き換えるターンの後、要約のファイルのリンクを押すと「このターンでの変更」の差分のタブが開く
    /// （T70。AG-13、DF-19）。ワークスペースは Git リポジトリにし、ターンの開始時と終了時を記録させる
    @MainActor
    func testClickingAFileInTheTurnSummaryOpensTheTurnChange() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["notes.txt"])
        launch.agentScenario = Self.writingScenario
        let (_, window) = try startAndSend("Update the notes", launch: launch)

        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let summaryRow = window.textViews.matching(NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", "agent-row-secondary", "notes.txt"
        )).firstMatch
        XCTAssertTrue(summaryRow.waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons.element(identifiedBy: "agent-turn-session-changes").exists)
        let link = summaryRow.links.firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.click()

        let tab = window.descendants(matching: .any).element(identifiedBy: "editor-turn-tab:notes.txt")
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        let title = window.staticTexts.element(identifiedBy: "diff-turn-title")
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, "Changes in This Turn")
    }

    /// ターンの差分のハンク見出しの「Accept Hunk」を押すと、そのハンクがステージされる。その後は読み替えられないので、
    /// ボタンが無効になり「Open Unstaged Diff」が出る（T73。RV-03、M4）
    @MainActor
    func testAcceptingAHunkInTheTurnDiffStagesIt() throws {
        let launch = try UITestLaunch(for: self)
        try UITestGit.makeRepository(launch, files: ["notes.txt"])
        launch.agentScenario = Self.writingScenario
        let (_, window) = try startAndSend("Update the notes", launch: launch)

        let summaryRow = window.textViews.matching(NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", "agent-row-secondary", "notes.txt"
        )).firstMatch
        XCTAssertTrue(summaryRow.waitForExistence(timeout: 10))
        let link = summaryRow.links.firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.click()

        let accept = window.buttons.element(identifiedBy: "diff-hunk-stage")
        XCTAssertTrue(accept.waitForEnabled(timeout: 10))
        XCTAssertEqual(accept.label, "Accept Hunk")
        accept.click()

        let openUnstaged = window.buttons.element(identifiedBy: "diff-turn-open-unstaged")
        XCTAssertTrue(openUnstaged.waitForExistence(timeout: 10))
        let staged = try UITestGit.run(["diff", "--cached"], in: launch.workspaceFolder)
        XCTAssertTrue(staged.contains("+changed by the agent"), staged)
        XCTAssertFalse(window.buttons.element(identifiedBy: "diff-hunk-stage").isEnabled)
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
        // 補完の一覧（標準の補完のウインドウ）が出るのを待ち、最初の候補を Return で決める。一覧は入力欄の子の
        // 要素として読まれ、候補は値に名前を持つテキストフィールドになる
        let candidate = field.textFields.matching(NSPredicate(format: "value == %@", "Sources/main.swift")).firstMatch
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        field.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(field.value as? String, "Explain @Sources/main.swift ")
        send.click()

        let user = window.textViews.element(identifiedBy: Self.userRowIdentifier)
        XCTAssertTrue(user.waitForExistence(timeout: 10))
        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertEqual(try sentTexts(in: launch), ["Explain ", "@Sources/main.swift"])
    }

    /// エディタの行に「コメントを追加…」（⌃⌘C）でコメントを書き、下書きの一覧の「すべて送信」で送ると、CLI に
    /// パスと行と本文を含む 1 つのメッセージが届き、下書きが消える（T72。RV-02、AG-05）
    @MainActor
    func testSendingReviewCommentsDeliversPathsAndBodies() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.scenario
        try launch.createItem("notes.txt")
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))

        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()
        let send = window.buttons.element(identifiedBy: Self.sendButtonIdentifier)
        XCTAssertTrue(send.waitForEnabled(timeout: 10))

        let row = window.outlines.element(identifiedBy: "file-tree").descendant(identifiedBy: "notes.txt")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.doubleClick()
        let editor = window.textViews.element(identifiedBy: Self.codeTextViewIdentifier)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.click()
        app.typeKey("c", modifierFlags: [.control, .command])
        let popover = app.descendant(identifiedBy: "editor-comment-popover")
        XCTAssertTrue(popover.waitForExistence(timeout: 5))
        let text = popover.textViews.element(identifiedBy: "diff-comment-text")
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.typeText("Explain this line.")
        app.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(popover.waitForNonExistence(timeout: 5))

        let drafts = window.buttons.element(identifiedBy: "agent-review-drafts")
        XCTAssertTrue(drafts.waitForExistence(timeout: 5))
        XCTAssertEqual(drafts.title, "Comment Drafts (1)")
        drafts.click()
        let sendAll = app.buttons.element(identifiedBy: "agent-review-drafts-send")
        XCTAssertTrue(sendAll.waitForEnabled(timeout: 5))
        sendAll.click()

        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let sent = try sentTexts(in: launch).joined()
        XCTAssertTrue(sent.contains("## `notes.txt:1`"), sent)
        XCTAssertTrue(sent.contains("Explain this line."), sent)
        XCTAssertTrue(drafts.waitForNonExistence(timeout: 5))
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

    /// ターンの途中でウィンドウを閉じると、先に確かめる。「キャンセル」なら閉じず、「閉じる」なら閉じる（T76。NFR-05、AG-03）
    @MainActor
    func testClosingTheWindowDuringATurnAsksFirst() throws {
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
        // 筋書きは中断の要求を待つので、ターンは終わらない
        XCTAssertTrue(window.textViews.element(identifiedBy: Self.agentRowIdentifier).waitForExistence(timeout: 10))

        app.typeKey("w", modifierFlags: [.command, .shift])
        let cancel = window.sheets.buttons.element(identifiedBy: "agent-stop-cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.exists)
        XCTAssertTrue(window.buttons.element(identifiedBy: Self.stopButtonIdentifier).exists)

        app.typeKey("w", modifierFlags: [.command, .shift])
        let close = window.sheets.buttons.element(identifiedBy: "agent-stop-confirm")
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.click()
        XCTAssertTrue(window.waitForNonExistence(timeout: 10))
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

    /// 「セッションを再開…」の一覧から前のセッションを選ぶと、以前の会話が出て、続きを送ると同じ ID で CLI を再開する
    /// （T69。AG-10、WS-05）
    @MainActor
    func testResumingASessionFromTheListShowsItsConversation() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.scenario
        let (app, window) = try startAndSend("First question", launch: launch)
        let reply = window.textViews.element(identifiedBy: Self.agentRowIdentifier)
        XCTAssertTrue(reply.waitForExistence(timeout: 10))

        // 新しいセッションに切り替えると会話が空になる（「New Session」「Resume Session…」のボタンは、セッションが
        // ないときだけ出るので、ここでは出ない）
        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()
        XCTAssertTrue(reply.waitForNonExistence(timeout: 10))

        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["Resume Session…"].click()
        let table = app.tables.element(identifiedBy: "agent-session-list")
        XCTAssertTrue(table.waitForExistence(timeout: 5))
        // 今のセッション（空のもの）は一覧に出ない
        XCTAssertTrue(table.staticTexts["First question"].waitForExistence(timeout: 10))
        XCTAssertFalse(table.staticTexts["(Untitled)"].exists)
        table.staticTexts["First question"].click()
        app.buttons.element(identifiedBy: "agent-session-list-resume").click()

        let user = window.textViews.element(identifiedBy: Self.userRowIdentifier)
        XCTAssertTrue(user.waitForExistence(timeout: 10))
        XCTAssertEqual(user.value as? String, "First question")
        XCTAssertEqual(reply.value as? String, "Hello from the fake agent.")

        let field = window.textViews.element(identifiedBy: Self.messageFieldIdentifier)
        let send = window.buttons.element(identifiedBy: Self.sendButtonIdentifier)
        XCTAssertTrue(send.waitForEnabled(timeout: 10))
        field.click()
        field.typeText("Second question")
        send.click()
        let userRows = window.textViews.matching(identifier: Self.userRowIdentifier)
        let agentRows = window.textViews.matching(identifier: Self.agentRowIdentifier)
        XCTAssertTrue(agentRows.element(boundBy: 1).waitForExistence(timeout: 10))
        XCTAssertEqual(userRows.element(boundBy: 1).value as? String, "Second question")

        // 最後の起動（偽の CLI は起動ごとにログを作り直す）は、新しいセッションでなく再開で、続きの本文を受け取った
        let arguments = try XCTUnwrap(lastLaunchArguments(in: launch))
        XCTAssertNotNil(argument(after: "--resume", in: arguments))
        XCTAssertNil(argument(after: "--session-id", in: arguments))
        let sentText = launch.receivedAgentLines.filter { $0["type"] as? String == "user" }.map { String(describing: $0["message"] ?? "") }
        XCTAssertEqual(sentText.count, 1)
        XCTAssertTrue(sentText.first?.contains("Second question") == true)
    }

    /// 偽の CLI の最後の起動の引数（ログの 1 行目の `arguments`）
    @MainActor
    private func lastLaunchArguments(in launch: UITestLaunch) throws -> [String]? {
        let text = try String(contentsOf: launch.agentLogFile, encoding: .utf8)
        return text.split(separator: "\n").lazy.compactMap { entry in
            let record = (try? JSONSerialization.jsonObject(with: Data(entry.utf8))) as? [String: Any]
            return record?["arguments"] as? [String]
        }.first
    }

    private func argument(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// 設定の「エージェント」のペインで送信キーを ⌘Return にすると、入力欄の Return は改行になり、⌘Return で送る
    /// （T75。AG-04、SET-06。計画 3 の Q3）
    @MainActor
    func testSendKeySettingChangesTheReturnKey() throws {
        let launch = try UITestLaunch(for: self)
        launch.agentScenario = Self.scenario
        let app = launch.makeApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let window = UITestLaunch.workspaceWindows(of: app).firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        app.menuBars.menuBarItems["Agent"].click()
        app.menuItems["New Session"].click()
        let field = window.textViews.element(identifiedBy: Self.messageFieldIdentifier)
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(window.buttons.element(identifiedBy: Self.sendButtonIdentifier).waitForEnabled(timeout: 10))

        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.matching(exactIdentifier: "settings-window").firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.toolbars.buttons["Agent"].click()
        let sendKey = settings.popUpButtons.element(identifiedBy: "settings-agent-send-key")
        XCTAssertTrue(sendKey.waitForExistence(timeout: 5))
        sendKey.click()
        settings.menuItems["Command-Return"].click()
        app.typeKey("w", modifierFlags: .command)

        window.click()
        field.click()
        field.typeText("First line")
        field.typeKey(.return, modifierFlags: [])
        field.typeText("Second line")
        XCTAssertEqual(field.value as? String, "First line\nSecond line")
        XCTAssertFalse(launch.receivedAgentLines.contains { $0["type"] as? String == "user" })

        field.typeKey(.return, modifierFlags: .command)
        XCTAssertTrue(window.textViews.element(identifiedBy: Self.userRowIdentifier).waitForExistence(timeout: 10))
        XCTAssertEqual(try sentTexts(in: launch), ["First line\nSecond line"])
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

    /// 偽の CLI が受け取った最初の発言の本文。本文 1 つだけの発言は `content` が文字列、参照を含む発言は
    /// 本文のブロックの並びで届く（`ClaudeCodeCodec.userMessage`）
    @MainActor
    private func sentTexts(in launch: UITestLaunch) throws -> [String] {
        let line = try XCTUnwrap(launch.receivedAgentLines.first { $0["type"] as? String == "user" })
        let content = (line["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return [text]
        }
        let blocks = try XCTUnwrap(content as? [[String: Any]], "\(String(describing: content))")
        return blocks.compactMap { $0["text"] as? String }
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
