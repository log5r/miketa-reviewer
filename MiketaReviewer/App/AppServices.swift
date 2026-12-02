import Foundation
import ProcessKit
import WorkspaceKit

/// アプリ全体で 1 つだけ共有するサービス（設計書 2.2）。
///
/// 共有するのは、設定、最近のフォルダ、信頼の記録、解決済みのシェル環境の 4 つに限る。各項目は後続のタスク
/// （設定は T10・T21、最近のフォルダは T04、信頼の記録は T05、シェル環境は T23）で足す。
/// グローバルなシングルトンにせず、`AppDelegate` が持って必要な部品に渡す。
final class AppServices {
    /// 設定を保存する UserDefaults。設定のモデルはこれを読み書きし、`UserDefaults.standard` を直接使わない。
    /// テストでは起動引数で保存先を差し替える（`AppLaunchConfiguration.makeUserDefaults()`）
    let userDefaults: UserDefaults
    /// 設定（T10 でエディタの項目を足した。自動保存は T13、外観と設定ウィンドウは T21）
    let settings: AppSettings
    /// 解決済みのシェル環境（設計書 4.2）。子プロセスを起動する部品（フェーズ 2 の git、フェーズ 3 のエージェントの CLI）は
    /// これを受け取り、起動のたびに `resolved()` を await する。取得は `AppDelegate` が起動直後に始める
    let shellEnvironment: ShellEnvironment
    /// 信頼の記録（T05、設計書 7.3）。すべてのウィンドウで共有する
    let trustStore: WorkspaceTrustStore
    /// 最近のフォルダ（T04。設計書 2.2）。テストでは起動引数でファイルかメモリに差し替える
    /// （`AppLaunchConfiguration.makeRecentFolderStore()`）
    let recentFolders: any RecentFolderStore

    /// - Parameters:
    ///   - stateStorage: 状態の保存先。信頼の記録（`trust.json`）もここに置く
    ///   - recentFolders: 最近のフォルダ。省くとメモリの上だけの一覧になる（ユーザーの最近使った項目に触れない）
    init(
        userDefaults: UserDefaults,
        shellEnvironment: ShellEnvironment,
        stateStorage: StateStorage,
        recentFolders: any RecentFolderStore = InMemoryRecentFolderStore()
    ) {
        self.userDefaults = userDefaults
        settings = AppSettings(userDefaults: userDefaults)
        self.shellEnvironment = shellEnvironment
        trustStore = WorkspaceTrustStore(storage: stateStorage)
        self.recentFolders = recentFolders
    }
}
