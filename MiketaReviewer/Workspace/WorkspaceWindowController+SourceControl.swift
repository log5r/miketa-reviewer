import AppKit
import WorkspaceKit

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
