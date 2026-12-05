import AppKit
import Foundation
import GitCLI
import GitKit
import LocalHost
import ProcessKit
import Testing
import WorkspaceKit
@testable import MiketaReviewer

/// ブランチピッカーとリモート操作の画面（T48。設計書 2.3 の「ブランチピッカーとリモート操作」、9 章。仕様 GIT-05〜GIT-08、NFR-09）。
///
/// コマンドの可否、プッシュ先、強制プッシュの確認と拒否の流れ、キャンセルは `WorkspaceKit` の `RemoteOperationsTests` で確かめる。
/// ここでは、ピッカーの中身、ツールバーの文字と読み上げ、メニュー、シートのボタン、失敗の文言を確かめる
@MainActor
struct SourceControlTests {
    private static let commit = ObjectID(hex: String(repeating: "a", count: 40))!

    private static func loaded(_ branch: BranchStatus) -> RepositoryState {
        let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)
        let gitDirectory = root.appending(path: ".git", directoryHint: .isDirectory)
        let location = RepositoryLocation(workTree: root, gitDirectory: gitDirectory, commonGitDirectory: gitDirectory)
        let mapping = RepositoryPathMapping(workspaceRoot: root, workTree: root)!
        return .loaded(RepositorySnapshot(location: location, mapping: mapping, status: RepositoryStatus(branch: branch, entries: [])))
    }

    // MARK: - ピッカーのメニュー

    /// 現在のブランチに印が付き、リモートのブランチは見出しの下、末尾に「新しいブランチ…」
    @Test func branchMenuItems() throws {
        let menu = BranchMenu(
            locals: [.init(name: "main", isCurrent: true), .init(name: "topic", isCurrent: false)],
            remotes: [.init(displayName: "origin/feature", branchName: "feature")]
        )
        let items = WorkspaceWindowController.branchMenuItems(for: menu)

        #expect(items.map(\.title) == [
            "main", "topic", SourceControlPresentation.remoteBranchesHeader, "origin/feature", "", SourceControlPresentation.newBranch,
        ])
        #expect(items[0].state == .on)
        #expect(items[1].state == .off)
        #expect(items[0].action == #selector(WorkspaceWindowController.switchToBranch(_:)))
        #expect(items[1].representedObject as? String == "topic")
        #expect(items[2].isSectionHeader)
        // リモートのブランチは、切り替えに短い名前を渡す（追跡するブランチを作る）
        #expect(items[3].representedObject as? String == "feature")
        #expect(items[4].isSeparatorItem)
        #expect(items[5].action == #selector(WorkspaceWindowController.createNewBranch(_:)))
        #expect(items.allSatisfy { $0.target == nil })
    }

    /// detached なら、先頭に無効の印の付いた項目を出す
    @Test func branchMenuShowsDetachedHead() {
        let menu = BranchMenu(isDetached: true, detachedCommit: Self.commit, locals: [.init(name: "main", isCurrent: false)], remotes: [])
        let items = WorkspaceWindowController.branchMenuItems(for: menu)

        #expect(items[0].title == SourceControlPresentation.detachedItemTitle(commit: Self.commit))
        #expect(items[0].title.contains("aaaaaaa"))
        #expect(!items[0].isEnabled)
        #expect(items[0].state == .on)
        #expect(items[1].state == .off)
        #expect(WorkspaceWindowController.branchMenuItems(for: nil).isEmpty)
    }

    // MARK: - ツールバー

    /// ahead/behind の数をボタンの文字と読み上げの値に入れる。0、上流がない、消えたときは入れない
    @Test func aheadAndBehindCounts() {
        let state = Self.loaded(BranchStatus(head: .branch("main"), commit: Self.commit, upstream: "origin/main", aheadBehind: AheadBehind(ahead: 2, behind: 3)))
        #expect(SourceControlPresentation.aheadCount(for: state) == 2)
        #expect(SourceControlPresentation.behindCount(for: state) == 3)
        #expect(SourceControlPresentation.pushAccessibilityValue(ahead: 2)?.contains("2") == true)
        #expect(SourceControlPresentation.pullAccessibilityValue(behind: 3)?.contains("3") == true)
        #expect(SourceControlPresentation.pushAccessibilityValue(ahead: nil) == nil)

        let inSync = Self.loaded(BranchStatus(head: .branch("main"), commit: Self.commit, upstream: "origin/main", aheadBehind: AheadBehind(ahead: 0, behind: 0)))
        #expect(SourceControlPresentation.aheadCount(for: inSync) == nil)
        #expect(SourceControlPresentation.behindCount(for: inSync) == nil)
        let gone = Self.loaded(BranchStatus(head: .branch("main"), commit: Self.commit, upstream: "origin/main"))
        #expect(SourceControlPresentation.aheadCount(for: gone) == nil)
        #expect(SourceControlPresentation.countTitle(nil).isEmpty)
        #expect(SourceControlPresentation.countTitle(12) == 12.formatted())
    }

    /// ピッカーの文字と読み上げの値。detached は短いハッシュで、読み上げで detached と分かる
    @Test func pickerTitleAndValue() {
        let branch = Self.loaded(BranchStatus(head: .branch("main"), commit: Self.commit))
        #expect(SourceControlPresentation.pickerTitle(for: branch) == "main")
        #expect(SourceControlPresentation.pickerAccessibilityValue(for: branch) == "main")

        let detached = Self.loaded(BranchStatus(head: .detached, commit: Self.commit))
        #expect(SourceControlPresentation.pickerTitle(for: detached) == "aaaaaaa")
        #expect(SourceControlPresentation.pickerAccessibilityValue(for: detached) == String(localized: "detached HEAD at \("aaaaaaa")"))
        #expect(SourceControlPresentation.pickerTitle(for: .restricted).isEmpty)
        #expect(SourceControlPresentation.pickerAccessibilityValue(for: .restricted) == nil)
    }

    /// 読み込んでいないときは項目を隠し、どれも実行できない。理由をヘルプタグに出す
    @Test func toolbarStateBeforeLoading() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "source-control-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = WorkspaceSession(rootURL: folder, host: try LocalWorkspaceHostFactory.make(folder))
        let state = SourceControlToolbarState.make(repository: session.repository.state, remote: session.remote, isBusy: false)

        #expect(!state.isVisible)
        #expect(state.activity == nil)
        for button in [state.branch, state.fetch, state.pull, state.push] {
            #expect(!button.isEnabled)
            #expect(button.help == SourceControlPresentation.reason(.unavailable))
        }
        session.close()
    }

    /// 進捗の文字。段階と割合があればそれを、なければ git の行を出す
    @Test func activityStatus() {
        #expect(SourceControlPresentation.status(for: .idle) == nil)
        #expect(SourceControlPresentation.status(for: .running(.fetch, nil)) == String(localized: "Fetching…"))
        let progress = RemoteProgress(parsing: "Receiving objects:  45% (9/20)")
        #expect(SourceControlPresentation.status(for: .running(.pull, progress))?.contains("Receiving objects") == true)
        #expect(SourceControlPresentation.status(for: .running(.push, RemoteProgress(line: "To example"))) == String(localized: "Pushing: \("To example")"))
    }

    /// 項目は状態の表示の並びに入り、ボタンはメニューと同じセレクタを送る
    @Test func toolbarItems() throws {
        let toolbar = WorkspaceToolbar(hasInspector: false)
        #expect(toolbar.statusItemIdentifiers == WorkspaceToolbar.sourceControlItemIdentifiers + [
            WorkspaceToolbar.agentStatusItemIdentifier, WorkspaceToolbar.restrictedModeItemIdentifier,
        ])

        let push = try #require(toolbar.makeSourceControlItem(WorkspaceToolbar.pushItemIdentifier))
        let button = try #require(push.view as? NSButton)
        #expect(button.action == #selector(WorkspaceWindowController.pushToRemote(_:)))
        #expect(button.target == nil)
        #expect(button.accessibilityIdentifier() == WorkspaceToolbar.SourceControlIdentifier.push)
        #expect(push.menuFormRepresentation?.action == #selector(WorkspaceWindowController.pushToRemote(_:)))
        #expect(push.isHidden)

        let picker = try #require(toolbar.makeSourceControlItem(WorkspaceToolbar.branchPickerItemIdentifier))
        let popUp = try #require(picker.view as? NSPopUpButton)
        #expect(popUp.pullsDown)
        #expect(popUp.accessibilityIdentifier() == WorkspaceToolbar.SourceControlIdentifier.branchPicker)

        let activity = try #require(toolbar.makeSourceControlItem(WorkspaceToolbar.remoteActivityItemIdentifier))
        let view = try #require(activity.view as? RemoteActivityView)
        #expect(view.stopButton.action == #selector(WorkspaceWindowController.cancelRemoteOperation(_:)))
        #expect(view.stopButton.accessibilityLabel() == SourceControlPresentation.stop)
        #expect(toolbar.makeSourceControlItem(WorkspaceToolbar.restrictedModeItemIdentifier) == nil)
    }

    // MARK: - メニュー

    /// ソース管理にフェッチ、プル、プッシュ（⌥ で強制プッシュ…）、新しいブランチ… が並ぶ。キー等価は付けない
    @Test func sourceControlMenuHasRemoteCommands() throws {
        let menu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[4].submenu)
        let actions = menu.items.map(\.action)
        let fetch = try #require(actions.firstIndex(of: #selector(WorkspaceWindowController.fetchFromRemote(_:))))
        #expect(actions[fetch + 1] == #selector(WorkspaceWindowController.pullFromRemote(_:)))
        #expect(actions[fetch + 2] == #selector(WorkspaceWindowController.pushToRemote(_:)))
        let force = menu.items[fetch + 3]
        #expect(force.action == #selector(WorkspaceWindowController.forcePushToRemote(_:)))
        #expect(force.isAlternate)
        #expect(force.keyEquivalentModifierMask == .option)
        #expect(menu.items[fetch + 2].keyEquivalentModifierMask.isEmpty)
        #expect(force.title == SourceControlPresentation.forcePush)
        #expect(menu.items[fetch + 4].isSeparatorItem)
        #expect(actions[fetch + 5] == #selector(WorkspaceWindowController.createNewBranch(_:)))
        for item in menu.items[fetch...(fetch + 5)] where !item.isSeparatorItem {
            #expect(item.keyEquivalent.isEmpty)
            #expect(item.target == nil)
        }
    }

    // MARK: - シート

    /// 強制プッシュの確認は「キャンセル」が既定で、「強制プッシュ」は破壊的な操作のボタン（既定にしない）
    @Test func forcePushConfirmationDefaultsToCancel() {
        let request = PushRequest(remote: "origin", branch: "main", force: .withLease(expected: nil))
        let alert = SourceControlAlert.makeForcePushAlert(request)

        #expect(alert.messageText.contains("main"))
        #expect(alert.messageText.contains("origin/main"))
        #expect(alert.buttons.count == 2)
        #expect(alert.buttons[0].title == SourceControlPresentation.cancel)
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[1].title == SourceControlPresentation.forcePushButton)
        #expect(alert.buttons[1].keyEquivalent.isEmpty)
        #expect(alert.buttons[1].hasDestructiveAction)
    }

    /// 拒否の知らせは「OK」が既定で、「強制プッシュ…」を選べる。git の出力を「詳細を表示」で確かめられる
    @Test func rejectedAlertOffersForcePush() {
        let record = CommandRecord(
            startedAt: Date(), duration: .milliseconds(10), executable: URL(filePath: "/usr/bin/git"),
            arguments: ["push"], workingDirectory: URL(filePath: "/tmp"),
            status: .exited(1), standardOutputTail: Data(), standardErrorTail: Data(" ! [rejected] main -> main (non-fast-forward)\n".utf8),
            isStandardErrorTruncated: false, origin: .user
        )
        let alert = SourceControlAlert.makeRejectedAlert(error: GitError.remoteFailed(.pushRejected(.nonFastForward), record))

        #expect(alert.messageText == SourceControlPresentation.rejectedTitle)
        #expect(alert.informativeText == SourceControlPresentation.rejectedText)
        #expect(alert.buttons.map(\.title) == [SourceControlPresentation.ok, SourceControlPresentation.forcePush])
        #expect(alert.accessoryView is ErrorDetailsView)
    }

    /// 新しいブランチのシートは、名前が空なら「作成」を無効にし、問題があれば閉じずに理由を出す
    @Test func newBranchSheetValidates() async throws {
        let sheet = NewBranchSheetController(hint: "hint") { name in name == "bad" ? "Bad name" : nil }
        var responses: [NSApplication.ModalResponse] = []
        sheet.onEnd = { responses.append($0) }
        _ = sheet.window
        #expect(!sheet.createButton.isEnabled)

        sheet.field.stringValue = "bad"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(sheet.createButton.isEnabled)
        sheet.create(nil)
        while sheet.validation != nil { await Task.yield() }
        #expect(responses.isEmpty)
        #expect(!sheet.problemLabel.isHidden)
        #expect(sheet.problemLabel.stringValue == "Bad name")

        sheet.field.stringValue = "topic"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(sheet.problemLabel.isHidden)
        sheet.create(nil)
        while sheet.validation != nil { await Task.yield() }
        #expect(responses == [.OK])
        #expect(sheet.acceptedName == "topic")
    }

    // MARK: - 失敗の文言

    /// 題は操作ごと。プッシュ先を決められない理由、キャンセルは知らせない
    @Test func remoteFailureContent() throws {
        let fetch = try #require(ErrorPresenter.content(forRemote: .fetch, error: GitError.gitNotFound(nil)))
        let pull = try #require(ErrorPresenter.content(forRemote: .pull, error: GitError.gitNotFound(nil)))
        let push = try #require(ErrorPresenter.content(forRemote: .push, error: RemoteOperationError.cannotPush(.noRemote)))
        #expect(Set([fetch.message, pull.message, push.message]).count == 3)
        #expect(push.informativeText == ErrorPresenter.pushDestinationReason(.noRemote))
        #expect(ErrorPresenter.pushDestinationReason(.detachedHead) != ErrorPresenter.pushDestinationReason(.noRemote))
        #expect(ErrorPresenter.content(forRemote: .fetch, error: CancellationError()) == nil)
        #expect(ErrorPresenter.content(forBranchSwitch: CancellationError(), creating: false) == nil)
        let switching = try #require(ErrorPresenter.content(forBranchSwitch: GitError.gitNotFound(nil), creating: false))
        let creating = try #require(ErrorPresenter.content(forBranchSwitch: GitError.gitNotFound(nil), creating: true))
        #expect(switching.message != creating.message)
    }

    /// 認証の失敗は原因と対処を示す（GIT-07）。SSH の鍵は ssh-agent への追加の手順を含む
    @Test func authenticationFailuresExplainRemedy() {
        #expect(ErrorPresenter.remoteFailureReason(.authentication(.sshKey)).contains("ssh-add"))
        #expect(ErrorPresenter.remoteFailureReason(.authentication(.httpsCredentials)).contains("git fetch"))
        #expect(ErrorPresenter.remoteFailureReason(.authentication(.hostKey)).contains("ssh -T"))
    }
}

/// ローカルのホストを作る（テスト用）
private enum LocalWorkspaceHostFactory {
    static func make(_ folder: URL) throws -> any WorkspaceHost {
        try LocalWorkspaceHost(folder: folder)
    }
}
