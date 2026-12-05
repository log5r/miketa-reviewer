import AppKit
import GitKit
import WorkspaceKit
import os

/// 表示 > ナビゲータ と ソース管理 のうち、ウィンドウの段で受けるコマンド（T40。設計書 2.3）
extension WorkspaceWindowController {
    /// 表示 > ナビゲータ > ファイル（⌘1）。サイドバーを畳んでいれば開く
    @objc func showFileNavigator(_ sender: Any?) {
        showNavigator(.files)
    }

    /// 表示 > ナビゲータ > 変更（⌘2）。サイドバーを畳んでいれば開く
    @objc func showChangesNavigator(_ sender: Any?) {
        showNavigator(.changes)
    }

    private func showNavigator(_ id: NavigatorID) {
        let item = splitViewController.navigatorItem
        if item.isCollapsed {
            item.isCollapsed = false
        }
        splitViewController.navigatorViewController.showNavigator(id)
    }

    /// ソース管理 > Git リポジトリを作成（WS-06、GIT-10）。変更のナビゲータを出して、そこから作る
    @objc func createGitRepository(_ sender: Any?) {
        guard canCreateGitRepository else { return }
        showNavigator(.changes)
        splitViewController.navigatorViewController.changesNavigator?.createRepository()
    }

    /// ソース管理 > コミット…（T47。計画 2 の G21）。変更のナビゲータを出して、件名の欄にフォーカスを移す
    @objc func showCommitMessage(_ sender: Any?) {
        guard canShowCommitMessage else { return }
        showNavigator(.changes)
        splitViewController.navigatorViewController.changesNavigator?.commitController.focusSubject()
    }

    /// コミットの入力欄を出せるか（信頼済みで、読み込み済み）
    var canShowCommitMessage: Bool {
        guard session.isTrusted, case .loaded = session.repository.state else { return false }
        return true
    }

    /// リポジトリを作れるか（信頼済みで、リポジトリでない）
    var canCreateGitRepository: Bool {
        guard session.isTrusted, case .notRepository = session.repository.state else { return false }
        return true
    }

    // MARK: - サブタイトル（T41。設計 2.5。仕様 WS-03）

    /// 現在のブランチ（detached なら短いハッシュ）をサブタイトルに出す。リポジトリでない、制限モード、使えない、
    /// 読み込み中は空。購読はウィンドウを閉じるときに止める
    func observeBranchForSubtitle() {
        guard subtitleObservation == nil else { return }
        let repository = session.repository
        subtitleObservation = Task { [weak self] in
            for await name in Observations({ repository.state.branchDisplayName }) {
                guard let self else { return }
                self.window?.subtitle = name ?? ""
            }
        }
    }
}

// MARK: - ブランチピッカーとリモート操作（T48。設計 2.3。仕様 GIT-05〜GIT-08）

extension WorkspaceWindowController {
    /// ソース管理 > フェッチ、ツールバーのフェッチ
    @objc func fetchFromRemote(_ sender: Any?) {
        runRemoteOperation(.fetch, command: .fetch) { remote, _ in try await remote.fetch() }
    }

    /// ソース管理 > プル、ツールバーのプル
    @objc func pullFromRemote(_ sender: Any?) {
        runRemoteOperation(.pull, command: .pull) { remote, _ in try await remote.pull() }
    }

    /// ソース管理 > プッシュ、ツールバーのプッシュ。拒否されたら強制プッシュを勧める
    @objc func pushToRemote(_ sender: Any?) {
        runRemoteOperation(.push, command: .push) { remote, prompts in try await remote.push(force: false, prompts: prompts) }
    }

    /// ソース管理 > 強制プッシュ…（プッシュの代替の項目。⌥）。必ず確かめる（GIT-06）
    @objc func forcePushToRemote(_ sender: Any?) {
        runRemoteOperation(.push, command: .forcePush) { remote, prompts in try await remote.push(force: true, prompts: prompts) }
    }

    /// ツールバーの進捗の中止。実行中のリモート操作（コミットしてプッシュを含む）を止める
    @objc func cancelRemoteOperation(_ sender: Any?) {
        session.remote.cancel()
    }

    /// ブランチピッカーの項目。項目の `representedObject` がブランチの名前
    @objc func switchToBranch(_ sender: Any?) {
        guard let name = (sender as? NSMenuItem)?.representedObject as? String, canRunSourceControl(.switchBranch), let window else { return }
        if case .loaded(let snapshot) = session.repository.state, snapshot.status.branch.head == .branch(name) { return }
        let remote = session.remote
        sourceControlTask = Task { [weak self] in
            do {
                try await remote.switchBranch(name)
            } catch {
                Self.sourceControlLogger.error("Switching branches failed: \(String(describing: error), privacy: .private)")
                if let content = ErrorPresenter.content(forBranchSwitch: error, creating: false) {
                    ErrorPresenter().present(content, for: window)
                }
            }
            self?.sourceControlTask = nil
        }
    }

    /// ソース管理 > 新しいブランチ…、ブランチピッカーの「新しいブランチ…」。HEAD から作って切り替える
    @objc func createNewBranch(_ sender: Any?) {
        guard canRunSourceControl(.createBranch), let window else { return }
        let remote = session.remote
        let prompter = sourceControlPrompter
        let hint = SourceControlPresentation.newBranchHint(from: session.repository.state)
        sourceControlTask = Task { [weak self] in
            let name = await prompter.newBranchName(hint: hint, on: window) { name in
                do {
                    return try await remote.validateNewBranchName(name).map { SourceControlPresentation.problem($0, name: name) }
                } catch {
                    return ErrorPresenter.content(forBranchSwitch: error, creating: true)?.informativeText
                }
            }
            if let name {
                do {
                    try await remote.createBranch(name)
                } catch {
                    Self.sourceControlLogger.error("Creating a branch failed: \(String(describing: error), privacy: .private)")
                    if let content = ErrorPresenter.content(forBranchSwitch: error, creating: true) {
                        ErrorPresenter().present(content, for: window)
                    }
                }
            }
            self?.sourceControlTask = nil
        }
    }

    /// リモート操作を始める。失敗はシートで知らせ、pull が競合で止まったら知らせる。成功したら何も出さない
    private func runRemoteOperation(
        _ kind: RemoteOperationKind,
        command: SourceControlCommand,
        _ operation: @escaping @MainActor (RemoteOperations, RemotePrompts) async throws -> RemoteOutcome
    ) {
        guard canRunSourceControl(command), let window else { return }
        let remote = session.remote
        let prompter = sourceControlPrompter
        let prompts = prompter.remotePrompts(for: window)
        sourceControlTask = Task { [weak self] in
            do {
                if case .stopped(let stopped) = try await operation(remote, prompts) {
                    let notice = SourceControlPresentation.pullStopped(stopped)
                    await prompter.inform(message: notice.message, informativeText: notice.informativeText, on: window)
                }
            } catch {
                Self.sourceControlLogger.error("A remote operation failed: \(String(describing: error), privacy: .private)")
                if let content = ErrorPresenter.content(forRemote: kind, error: error) {
                    ErrorPresenter().present(content, for: window)
                }
            }
            self?.sourceControlTask = nil
        }
    }

    // MARK: - 可否

    /// コマンドを始められるか（信頼済みで、ウィンドウがほかのブランチ・リモートの操作を進めておらず、モデルが許す）
    func canRunSourceControl(_ command: SourceControlCommand) -> Bool {
        session.isTrusted && sourceControlTask == nil && session.remote.blocker(for: command) == nil
    }

    /// 実行中のリモート操作を止められるか
    var canCancelRemoteOperation: Bool {
        if case .running = session.remote.activity { true } else { false }
    }

    /// メニューの項目の有効・無効。実行できなければ理由をヘルプタグに出す
    func validateSourceControlItem(_ menuItem: NSMenuItem) -> Bool {
        let command: SourceControlCommand = switch menuItem.action {
        case #selector(fetchFromRemote(_:)): .fetch
        case #selector(pullFromRemote(_:)): .pull
        case #selector(pushToRemote(_:)): .push
        case #selector(forcePushToRemote(_:)): .forcePush
        case #selector(createNewBranch(_:)): .createBranch
        default: .switchBranch
        }
        let blocker = session.remote.blocker(for: command) ?? (sourceControlTask == nil ? nil : .busy)
        if command != .switchBranch {
            menuItem.toolTip = blocker.map(SourceControlPresentation.reason)
        }
        return session.isTrusted && blocker == nil
    }

    // MARK: - ツールバー

    /// リポジトリの状態とリモート操作を購読して、ツールバーの Git の項目と進行中の操作のバナー（T49）に当てる。購読はウィンドウを閉じるときに止める
    func observeSourceControl() {
        guard sourceControlObservation == nil else { return }
        let session = session
        sourceControlObservation = Task { [weak self] in
            // 状態そのものを読む（ahead/behind の数の変化も受ける）。当てるだけで git は実行しない
            for await _ in Observations({ (session.repository.state, session.remote.activity, session.remote.remotes, session.remote.refs, session.trust) }) {
                guard let self else { return }
                self.updateSourceControlItems()
            }
        }
    }

    /// ツールバーの Git の項目と進行中の操作のバナーを、いまの状態に合わせる
    func updateSourceControlItems() {
        let state = SourceControlToolbarState.make(
            repository: session.isTrusted ? session.repository.state : .restricted,
            remote: session.remote,
            isBusy: sourceControlTask != nil
        )
        toolbar.applySourceControl(state)
        updateOperationBanner()
        if isBranchMenuOpen, let menu = toolbar.branchPopUp?.menu {
            rebuildBranchMenu(menu)
        }
    }

    // MARK: - ブランチピッカーのメニュー

    /// メニューの中身を作り直す。最初の項目はプルダウンの見出し
    func rebuildBranchMenu(_ menu: NSMenu) {
        let title = toolbar.sourceControlState?.branch.title ?? ""
        menu.removeAllItems()
        menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        for item in Self.branchMenuItems(for: currentBranchMenu) {
            menu.addItem(item)
        }
        if let popUp = toolbar.branchPopUp {
            WorkspaceToolbar.setPickerTitle(title, of: popUp)
        }
    }

    /// いまのピッカーの中身。読み込み済みでなければ nil
    var currentBranchMenu: BranchMenu? {
        guard session.isTrusted, case .loaded(let snapshot) = session.repository.state else { return nil }
        return BranchMenu.make(branch: snapshot.status.branch, refs: session.remote.refs, remotes: session.remote.remotes)
    }

    /// ピッカーのメニューの項目（見出しを除く）。detached の印、ローカルのブランチ、リモートのブランチ、新しいブランチ…
    static func branchMenuItems(for content: BranchMenu?) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        guard let content else { return items }
        if content.isDetached {
            let detached = NSMenuItem(title: SourceControlPresentation.detachedItemTitle(commit: content.detachedCommit), action: nil, keyEquivalent: "")
            detached.state = .on
            detached.isEnabled = false
            items.append(detached)
        }
        for local in content.locals {
            let item = NSMenuItem(title: local.name, action: #selector(switchToBranch(_:)), keyEquivalent: "")
            item.representedObject = local.name
            item.state = local.isCurrent ? .on : .off
            items.append(item)
        }
        if !content.remotes.isEmpty {
            items.append(.sectionHeader(title: SourceControlPresentation.remoteBranchesHeader))
            for remote in content.remotes {
                let item = NSMenuItem(title: remote.displayName, action: #selector(switchToBranch(_:)), keyEquivalent: "")
                item.representedObject = remote.branchName
                items.append(item)
            }
        }
        items.append(.separator())
        items.append(NSMenuItem(title: SourceControlPresentation.newBranch, action: #selector(createNewBranch(_:)), keyEquivalent: ""))
        return items
    }

    static let sourceControlLogger = Logger(subsystem: AppLog.subsystem, category: "App.sourceControl")
}

extension WorkspaceWindowController: NSMenuDelegate {
    /// ブランチピッカーのメニューを開く直前に作り直す
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildBranchMenu(menu)
    }

    /// 開いたら一覧を読み直す（読み終えたら、開いている間に作り直す）
    func menuWillOpen(_ menu: NSMenu) {
        isBranchMenuOpen = true
        let remote = session.remote
        Task { await remote.refreshRefs() }
    }

    func menuDidClose(_ menu: NSMenu) {
        isBranchMenuOpen = false
    }
}
