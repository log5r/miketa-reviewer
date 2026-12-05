import AppKit
import Foundation
import GitCLI
import LocalHost
import ProcessKit
import WorkspaceKit

/// 起動のしかたによって変わる設定。通常の起動、ユニットテストのホストとしての起動、
/// DEBUG の起動引数（`DebugLaunchOptions`）による起動を区別する。
struct AppLaunchConfiguration {
    /// ユニットテスト（`MiketaReviewerTests`）のホストとして起動されたか。
    ///
    /// 真のときは、起動時にウィンドウやパネルを出さず、ユーザーの状態（UserDefaults、ウィンドウの復元）を
    /// 読み書きしない。UI テストで起動されたアプリはテストのホストではないので偽になる。
    var isUnitTestHost: Bool
    /// DEBUG ビルドでだけ受け付ける起動引数
    var debugOptions: DebugLaunchOptions

    /// 現在のプロセスの設定。
    static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppLaunchConfiguration {
        AppLaunchConfiguration(
            isUnitTestHost: isUnitTestHost(environment: environment),
            debugOptions: .current()
        )
    }

    /// テストのホストとして起動されたアプリには、XCTest がテストの構成ファイルの場所を環境変数で渡す。
    static func isUnitTestHost(environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
    }

    /// 起動時に開くフォルダ。テストのホストでは何も開かない。
    var foldersToOpenAtLaunch: [URL] {
        isUnitTestHost ? [] : debugOptions.foldersToOpen
    }

    /// エージェントの通知の口（T74。設計書 2.2）。ユニットテストのホストと、状態の保存先を差し替えた起動（UI テスト）は
    /// 通知センターを使わない（許可のダイアログを出さない）
    func makeNotificationPoster() -> any AgentNotificationPosting {
        if isUnitTestHost || debugOptions.stateDirectory != nil {
            return DisabledNotificationPoster()
        }
        return UserNotificationPoster()
    }

    /// 設定の保存先。
    ///
    /// - テストのホスト: 一時ディレクトリの使い捨てのファイル
    /// - `-MiketaUserDefaultsPath` の指定あり: そのファイル
    /// - それ以外: `UserDefaults.standard`
    func makeUserDefaults() -> UserDefaults {
        if isUnitTestHost {
            let file = FileManager.default.temporaryDirectory
                .appending(path: "MiketaReviewerTestHost-\(UUID().uuidString).plist", directoryHint: .notDirectory)
            return Self.userDefaults(storedAt: file)
        }
        if let file = debugOptions.userDefaultsFile {
            return Self.userDefaults(storedAt: file)
        }
        return .standard
    }

    /// 状態の保存先（設計書 7.1、7.2、10.2）。
    ///
    /// - テストのホスト: 一時ディレクトリの使い捨てのディレクトリ（作らない。書くときに作られる）
    /// - `-MiketaStateDirectory` の指定あり: そのディレクトリ
    /// - それ以外: `~/Library/Application Support/MiketaReviewer/`
    func makeStateStorage() -> StateStorage {
        if isUnitTestHost {
            return StateStorage(rootURL: FileManager.default.temporaryDirectory
                .appending(path: "MiketaReviewerTestHost-State-\(UUID().uuidString)", directoryHint: .isDirectory))
        }
        if let directory = debugOptions.stateDirectory {
            return StateStorage(rootURL: directory)
        }
        return StateStorage(rootURL: Self.applicationSupportStateDirectory)
    }

    /// フォルダを開くときの信頼の扱い（WS-07、設計書 2.2）。
    ///
    /// DEBUG の起動引数 `-MiketaTrustWorkspaces YES` があるときだけ、確認を出さずにすべて信頼済みとして扱う。
    /// それ以外（テストのホストを含む）は、記録を読み、記録がなければ確認する。
    func trustPolicy(store: WorkspaceTrustStore) -> WorkspaceTrustPolicy {
        debugOptions.trustsAllWorkspaces ? .assumeTrusted : .ask(store: store, prompter: WorkspaceTrustAlert())
    }

    /// 最近のフォルダの読み書き先（設計書 2.2、10.2）。
    ///
    /// - テストのホスト: メモリの上だけ（ユーザーの最近使った項目に触れない）
    /// - `-MiketaRecentFoldersFile` の指定あり: そのファイル
    /// - それ以外: ユーザーの最近使った項目（`NSDocumentController`）
    func makeRecentFolderStore() -> any RecentFolderStore {
        if isUnitTestHost {
            return InMemoryRecentFolderStore()
        }
        if let file = debugOptions.recentFoldersFile {
            return FileRecentFolderStore(fileURL: file)
        }
        return SystemRecentFolderStore()
    }

    /// 起動時に開くフォルダが起動引数にあるか（ウェルカムウィンドウの判定に使う。設計書 2.2）
    var hasFoldersToOpenAtLaunch: Bool {
        !foldersToOpenAtLaunch.isEmpty
    }

    /// ファイルのコマンド（パスのコピー、Finder に表示。FT-05）が使うシステムとのやりとり（設計書 2.5、10.2）。
    ///
    /// - テストのホスト: 使い捨ての名前のペーストボード（ユーザーのクリップボードに触れない）。デフォルトのアプリで開くは何もしない
    /// - `-MiketaPasteboardName` の指定あり: その名前のペーストボード
    /// - それ以外: 一般のペーストボード
    func makeFileCommandEnvironment() -> FileCommandEnvironment {
        if isUnitTestHost {
            var environment = FileCommandEnvironment.live(pasteboard: .withUniqueName())
            environment.openWithDefaultApp = { _ in }
            return environment
        }
        if let name = debugOptions.pasteboardName {
            return .live(pasteboard: NSPasteboard(name: NSPasteboard.Name(name)))
        }
        return .live()
    }

    /// ゴミ箱に入れる操作（T14）で、ユーザーのゴミ箱の代わりに移すディレクトリ（設計書 3.5、10.2）。
    ///
    /// - `-MiketaTrashDirectory` の指定あり: そのディレクトリ
    /// - それ以外: nil（ユーザーのゴミ箱）。テストのホストのアプリはフォルダを開かないので、ここでは切り替えない
    var trashDirectory: URL? {
        debugOptions.trashDirectory
    }

    /// ワークスペースのホストが git を実行するための設定（T34。設計書 3.5、10.2）。
    ///
    /// - `-MiketaIsolateGitConfig YES`: ユーザーとシステムの git の設定を読ませない（git を実行する UI テスト）
    /// - 設定の git のパス（SET-05。T52）は、ホストが開くたびに `settings` から読む（nil なら探す。設計書 3.5、4.3）
    func makeGitConfiguration(shellEnvironment: ShellEnvironment, settings: AppSettings) -> LocalGitConfiguration {
        var executor = GitRepositoryExecutor.Configuration()
        if debugOptions.isolatesGitConfig {
            executor.environmentOverrides = Self.gitConfigIsolation
        }
        return LocalGitConfiguration(
            shellEnvironment: shellEnvironment,
            gitOverride: { @MainActor in settings.gitExecutablePath },
            executor: executor
        )
    }

    /// ワークスペースのホストがエージェントの CLI を起動するための設定（T64。設計書 6.7、10.2）。
    ///
    /// - テストのホスト: nil（エージェントを使わない。ユニットテストがユーザーの `claude` を起動しない）
    /// - `-MiketaClaudeExecutable` の指定あり: PATH を探さず、その実行ファイルを使う（UI テストの偽の CLI）
    /// - それ以外: 設定の `claude` のパス（SET-06。T75）を開始のたびに読み、なければシェル環境の PATH から探す
    func makeAgentConfiguration(shellEnvironment: ShellEnvironment, settings: AppSettings) -> LocalAgentConfiguration? {
        if isUnitTestHost {
            return nil
        }
        if let override = debugOptions.claudeExecutable {
            return LocalAgentConfiguration(shellEnvironment: shellEnvironment, claudeOverride: { override })
        }
        return LocalAgentConfiguration(shellEnvironment: shellEnvironment, claudeOverride: { @MainActor in settings.claudeExecutablePath })
    }

    /// ユーザーとシステムの git の設定を読ませない変数（設計書 10.1、10.2）
    static let gitConfigIsolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

    /// 通常の起動での状態の保存先のルート。バンドル ID は仮の値なので、フォルダ名はアプリ名で固定する
    static var applicationSupportStateDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "MiketaReviewer", directoryHint: .isDirectory)
    }

    /// 解決済みのシェル環境（設計書 2.2、4.2）。
    ///
    /// - テストのホスト、`-MiketaResolveShellEnvironment NO`: ログインシェルを実行せず、アプリの環境で固定する
    /// - それ以外: ログインシェルから取得する。取得は `AppDelegate` が起動直後に始める
    func makeShellEnvironment(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellEnvironment {
        if isUnitTestHost || !debugOptions.resolvesShellEnvironment {
            return ShellEnvironment(fixed: ProcessEnvironment(environment))
        }
        return ShellEnvironment(configuration: .current())
    }

    /// `file` に保存する UserDefaults。
    ///
    /// スイート名に絶対パスを渡すと、そのパスに `.plist` を付けたファイルに保存される（実機、macOS 27.2）。
    /// そのため、`file` の拡張子 `.plist` を除いてスイート名にする。
    static func userDefaults(storedAt file: URL) -> UserDefaults {
        let suitePath = file.pathExtension == "plist"
            ? file.deletingPathExtension().path(percentEncoded: false)
            : file.path(percentEncoded: false)
        // nil になるのはスイート名がアプリのバンドル ID か NSGlobalDomain のときだけで、絶対パスは当たらない。
        // ユーザーの設定に書き込まないよう、standard に戻さずに止める
        guard let defaults = UserDefaults(suiteName: suitePath) else {
            preconditionFailure("UserDefaults suite could not be created for an absolute path")
        }
        return defaults
    }
}
