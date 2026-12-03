import Foundation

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

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
        settings = AppSettings(userDefaults: userDefaults)
    }
}
