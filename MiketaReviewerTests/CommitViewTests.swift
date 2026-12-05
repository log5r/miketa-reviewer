import AppKit
import Foundation
import GitCLI
import GitKit
import LocalHost
import ProcessKit
import Testing
import WorkspaceKit
@testable import MiketaReviewer

/// コミットの入力欄（T47。設計書 2.3 の「コミットの入力欄」、9 章。仕様 GIT-04、GIT-08、NFR-09）。
///
/// コミットの可否とメッセージの組み立て、コミットしてプッシュの順序は `WorkspaceKit` の `CommitComposerTests` で確かめる。
/// ここでは、キーの扱い、表示の切り替え、文言を確かめる
@MainActor
struct CommitViewTests {
    // MARK: - ⌘↩（GIT-04）

    private static func keyEvent(_ characters: String, modifiers: NSEvent.ModifierFlags, keyCode: UInt16 = 36) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
    }

    /// ⌘↩ とテンキーの ⌘Enter だけがコミットのキー。Return だけ、ほかの修飾キーつきは違う
    @Test func commitKeyIsCommandReturn() throws {
        #expect(CommitPanelView.isCommitKey(try Self.keyEvent("\r", modifiers: .command)))
        #expect(CommitPanelView.isCommitKey(try Self.keyEvent("\u{3}", modifiers: [.command, .numericPad], keyCode: 76)))
        #expect(!CommitPanelView.isCommitKey(try Self.keyEvent("\r", modifiers: [])))
        #expect(!CommitPanelView.isCommitKey(try Self.keyEvent("\r", modifiers: [.command, .option])))
        #expect(!CommitPanelView.isCommitKey(try Self.keyEvent("\r", modifiers: [.command, .shift])))
        #expect(!CommitPanelView.isCommitKey(try Self.keyEvent("s", modifiers: .command)))
    }

    /// ⌘↩ は、入力欄にフォーカスがあるときだけ受ける。IME の変換中は何もしない（受けるが、コミットしない）
    @Test func commitKeyWorksOnlyInTheMessage() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: window.contentLayoutRect)
        window.contentView = content
        let panel = CommitPanelView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let message = CommitBodyTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        panel.addSubview(message)
        let outside = NSTextView(frame: NSRect(x: 0, y: 120, width: 300, height: 60))
        content.addSubview(panel)
        content.addSubview(outside)
        var commits = 0
        panel.onCommitKey = { commits += 1 }
        let commandReturn = try Self.keyEvent("\r", modifiers: .command)

        window.makeFirstResponder(message)
        #expect(panel.performKeyEquivalent(with: commandReturn))
        #expect(commits == 1)

        message.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(message.hasMarkedText())
        #expect(panel.performKeyEquivalent(with: commandReturn))
        #expect(commits == 1)
        message.unmarkText()

        window.makeFirstResponder(outside)
        #expect(!panel.performKeyEquivalent(with: commandReturn))
        #expect(commits == 1)
    }

    // MARK: - 表示

    private func makeNavigator() throws -> (ChangesNavigatorViewController, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "commit-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = WorkspaceSession(rootURL: folder, host: try LocalWorkspaceHost(folder: folder))
        let controller = ChangesNavigatorViewController(session: session, commands: .live(), settings: EditorTestSupport.makeSettings())
        controller.loadViewIfNeeded()
        return (controller, folder)
    }

    /// 入力欄は一覧のときだけ出し（変更がなくても出す）、状態の表示では隠す
    @Test func commitAreaIsShownWithTheList() throws {
        let (controller, folder) = try makeNavigator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mapping = try #require(RepositoryPathMapping(workspaceRoot: folder, workTree: folder))
        let empty = ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil), entries: []), mapping: mapping)

        controller.apply(.placeholder(ChangesPresentation.placeholder(for: .restricted)!))
        #expect(controller.commitController.view.isHidden)

        controller.apply(.list(empty, refreshFailed: false))
        #expect(!controller.commitController.view.isHidden)

        controller.apply(.placeholder(ChangesPresentation.placeholder(for: .notRepository)!))
        #expect(controller.commitController.view.isHidden)
    }

    /// 読み込み済みでなければ、コミットのボタンも amend も使えない。読み上げのラベルと識別子が付いている（NFR-09）
    @Test func controlsAreDisabledUntilLoaded() throws {
        let (controller, folder) = try makeNavigator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let commit = controller.commitController
        commit.subjectField.stringValue = "Fix"
        commit.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: commit.subjectField))
        commit.updateControls()

        #expect(commit.composer.subject == "Fix")
        #expect(!commit.canCommit)
        #expect(!commit.commitButton.isEnabled)
        #expect(!commit.amendCheckbox.isEnabled)
        #expect(commit.commitButton.toolTip == CommitPresentation.commitHelp(for: .unavailable))
        #expect(commit.cancelButton.isHidden)
        #expect(commit.subjectField.accessibilityLabel() == CommitPresentation.subjectPlaceholder)
        #expect(commit.bodyTextView.accessibilityLabel() == CommitPresentation.bodyPlaceholder)
        #expect(commit.subjectField.accessibilityIdentifier() == CommitViewController.Identifier.subject)
        #expect(!commit.validateMenuItem(NSMenuItem(title: "", action: #selector(CommitViewController.commitAndPush(_:)), keyEquivalent: "")))
    }

    /// 件名の欄の Return は本文の欄へ移る（コミットしない）
    @Test func returnInSubjectMovesToBody() throws {
        let (controller, folder) = try makeNavigator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = controller
        let mapping = try #require(RepositoryPathMapping(workspaceRoot: folder, workTree: folder))
        controller.apply(.list(ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil), entries: []), mapping: mapping), refreshFailed: false))
        let commit = controller.commitController

        let handled = commit.control(commit.subjectField, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(handled)
        #expect(window.firstResponder === commit.bodyTextView)
        #expect(!commit.control(commit.subjectField, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))))
    }

    /// 入力欄は中身の高さだけを取り、残りは一覧に回る。区切りは横の線のまま。
    /// アプリのウィンドウでは、区切りの高さを決めていないと一覧の高さが 0 になった（`ChangesNavigatorUITests` で判明。
    /// このテストの単独のウィンドウでは再現しないので、崩れの再発は UI テストで確かめる）
    @Test func commitAreaTakesOnlyItsContentHeight() throws {
        let (controller, folder) = try makeNavigator()
        defer { try? FileManager.default.removeItem(at: folder) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 160, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 160, height: 600))
        let mapping = try #require(RepositoryPathMapping(workspaceRoot: folder, workTree: folder))
        // 空の一覧を出してから、変更のある一覧に入れ替える（UI テストで一覧が潰れたときと同じ順）
        controller.apply(.list(ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil), entries: []), mapping: mapping), refreshFailed: false))
        controller.view.layoutSubtreeIfNeeded()
        let entry = StatusEntry.untracked(RepoPath("a.txt"))
        controller.apply(.list(ChangeList(status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: nil), entries: [entry]), mapping: mapping), refreshFailed: false))
        controller.view.layoutSubtreeIfNeeded()

        let commitView = controller.commitController.view
        #expect(commitView.frame.height < 250, "commit area: \(commitView.frame)")
        let scrollView = try #require(controller.outlineView.enclosingScrollView)
        #expect(scrollView.frame.height > 300, "list: \(scrollView.frame)")
        let separator = try #require(commitView.subviews.first { ($0 as? NSBox)?.boxType == .separator })
        #expect(separator.frame.width > separator.frame.height)
    }

    // MARK: - 文言

    /// コミットできない理由ごとに違うヘルプタグ。進捗の行はプッシュの段階と割合を出す
    @Test func presentationTexts() throws {
        let blockers: [CommitBlocker?] = [nil, .unavailable, .emptySubject, .nothingStaged, .unresolvedConflicts]
        #expect(Set(blockers.map(CommitPresentation.commitHelp(for:))).count == blockers.count)
        #expect(CommitPresentation.status(for: .idle) == nil)
        #expect(CommitPresentation.status(for: .committing) != nil)
        let progress = try #require(RemoteProgress(parsing: "Writing objects:  45% (9/20)"))
        let pushing = try #require(CommitPresentation.status(for: .pushing(progress)))
        #expect(pushing.contains("Writing objects"))
        #expect(pushing.contains("45"))
        let line = try #require(RemoteProgress(parsing: "To example.com:repo.git"))
        #expect(try #require(CommitPresentation.status(for: .pushing(line))).contains("To example.com:repo.git"))
    }

    // MARK: - 失敗の表示（GIT-08）

    private static func record(stderr: String, stdout: String = "", status: TerminationStatus? = .exited(1), truncated: Bool = false) -> CommandRecord {
        CommandRecord(
            startedAt: Date(), duration: .milliseconds(10), executable: URL(filePath: "/usr/bin/git"),
            arguments: ["-c", "core.quotePath=false", "commit", "-F", "-", "--signoff"], workingDirectory: URL(filePath: "/tmp/My Repo"),
            status: status, standardOutputTail: Data(stdout.utf8), standardErrorTail: Data(stderr.utf8),
            isStandardErrorTruncated: truncated, origin: .user
        )
    }

    /// フックの失敗は、説明に標準エラーの最後の行を、詳細にコマンドと出力の全体を出す
    @Test func hookFailureShowsOutput() throws {
        let stderr = (1...8).map { "line \($0)" }.joined(separator: "\n") + "\n\n"
        let error = GitError.commandFailed(Self.record(stderr: stderr, stdout: "stdout text\n", truncated: true))
        let content = try #require(ErrorPresenter.content(forCommit: error))

        #expect(content.message == String(localized: "The commit couldn’t be created."))
        #expect(content.informativeText == "line 4\nline 5\nline 6\nline 7\nline 8")
        let details = try #require(content.details)
        #expect(details.hasPrefix("$ /usr/bin/git -c core.quotePath=false commit -F - --signoff\n"))
        #expect(details.contains("/tmp/My Repo"))
        #expect(details.contains("line 1\n"))
        #expect(details.contains("stdout text"))
        #expect(details.contains(String(localized: "(Only the end of the output is shown.)")))
    }

    /// 出力がなければ、説明は終了の状態。シグナルと、終わる前に止めたときも分かる
    @Test func emptyOutputDescribesTermination() {
        let exited = ErrorPresenter.summary(of: Self.record(stderr: "  \n"))
        let signaled = ErrorPresenter.summary(of: Self.record(stderr: "", status: .signaled(9)))
        let stopped = ErrorPresenter.summary(of: Self.record(stderr: "", status: nil))
        #expect(exited.contains("1"))
        #expect(signaled.contains("9"))
        #expect(Set([exited, signaled, stopped]).count == 3)
    }

    /// 空白や引用符を含む引数は、端末に貼れる形にする
    @Test func detailsQuoteArguments() {
        var record = Self.record(stderr: "x")
        record.arguments = ["commit", "-m", "it's done"]
        #expect(ErrorPresenter.details(of: record).hasPrefix("$ /usr/bin/git commit -m 'it'\\''s done'\n"))
    }

    /// コミットしてプッシュの失敗は、コミットしたかどうかを題で分ける。キャンセルは知らせない
    @Test func pushFailuresSayWhetherCommitted() throws {
        let commit = ObjectID(hex: String(repeating: "c", count: 40))!
        let rejected = GitError.remoteFailed(.pushRejected(.nonFastForward), Self.record(stderr: "! [rejected]"))
        let pushed = try #require(ErrorPresenter.content(forCommit: CommitError.pushFailed(commit: commit, underlying: rejected)))
        #expect(pushed.message == String(localized: "The commit was created, but it couldn’t be pushed."))
        #expect(pushed.informativeText == ErrorPresenter.remoteFailureReason(.pushRejected(.nonFastForward)))
        #expect(pushed.details?.contains("! [rejected]") == true)

        let noRemote = try #require(ErrorPresenter.content(forCommit: CommitError.cannotPush(.noRemote)))
        let detached = try #require(ErrorPresenter.content(forCommit: CommitError.cannotPush(.detachedHead)))
        #expect(noRemote.message == String(localized: "The commit couldn’t be pushed."))
        #expect(noRemote.informativeText != detached.informativeText)
        #expect(noRemote.details == nil)

        #expect(ErrorPresenter.content(forCommit: CommitError.pushFailed(commit: commit, underlying: CancellationError())) == nil)
        #expect(ErrorPresenter.content(forCommit: CancellationError()) == nil)
    }

    /// 認証の失敗と拒否は、種類ごとに違う文
    @Test func remoteFailureReasonsDiffer() {
        let failures: [RemoteFailure] = AuthenticationFailure.allCases.map { .authentication($0) } + PushRejection.allCases.map { .pushRejected($0) }
        #expect(Set(failures.map(ErrorPresenter.remoteFailureReason)).count == failures.count)
    }

    /// 詳細のあるアラートには「詳細を表示」が付き、開くと git の出力が見える。詳細がなければ付けない
    @Test func alertHasDetailsDisclosure() throws {
        let alert = ErrorPresenter.makeAlert(ErrorPresenter.Content(message: "m", informativeText: "i", details: "git output"))
        let details = try #require(alert.accessoryView as? ErrorDetailsView)
        #expect(!details.isExpanded)
        #expect(details.toggle.title == String(localized: "Show Details"))
        #expect(details.textView.string == "git output")
        #expect(!details.textView.isEditable)
        details.setExpanded(true)
        #expect(details.isExpanded)
        #expect(details.toggle.state == .on)

        #expect(ErrorPresenter.makeAlert(ErrorPresenter.Content(message: "m", informativeText: "i")).accessoryView == nil)
    }

    /// git の失敗は、ほかの操作（ステージなど）でも詳細つきで知らせる
    @Test func genericGitFailureHasDetails() throws {
        let content = try #require(ErrorPresenter.content(for: GitError.commandFailed(Self.record(stderr: "fatal: bad"))))
        #expect(content.message == String(localized: "The Git operation couldn’t be completed."))
        #expect(content.informativeText == "fatal: bad")
        #expect(content.details != nil)
    }
}
