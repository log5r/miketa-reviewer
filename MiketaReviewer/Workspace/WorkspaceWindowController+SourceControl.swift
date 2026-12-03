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

    /// リポジトリを作れるか（信頼済みで、リポジトリでない）
    var canCreateGitRepository: Bool {
        guard session.isTrusted, case .notRepository = session.repository.state else { return false }
        return true
    }
}
