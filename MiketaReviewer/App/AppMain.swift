import AppKit

/// アプリのエントリポイント（設計書 2.1）。`NSApplication` に `AppDelegate` を設定して動かす。
@main
enum AppMain {
    static func main() {
        let configuration = AppLaunchConfiguration.current()
        if configuration.isUnitTestHost {
            ignoreSavedWindowState()
        }
        let application = NSApplication.shared
        let delegate = AppDelegate(configuration: configuration)
        // NSApplication は delegate を弱く参照するので、ここで寿命を保つ
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    /// ユニットテストのホストでは、ユーザーが前回使ったときのウィンドウの状態を読まない。
    /// UI テストで起動引数 `-ApplePersistenceIgnoreState YES` を渡すのと同じことを、引数ドメインに入れて行う。
    private static func ignoreSavedWindowState() {
        let defaults = UserDefaults.standard
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["ApplePersistenceIgnoreState"] = true
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}
