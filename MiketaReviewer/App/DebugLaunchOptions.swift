import Foundation
import os

/// DEBUG ビルドでだけ受け付ける起動引数（設計書 10.2）。UI テストで、開くフォルダを指定したり、
/// ユーザーの状態から隔離したりするために使う。
///
/// 形式は UserDefaults の引数ドメインと同じ `-名前 値` の組にする。値を取らない引数は作らない
/// （真偽値は `YES` / `NO` で渡す）。Release ビルドでは引数を読まず、すべて既定値になる。
///
/// 項目を足すときは、プロパティと `parsers` の 1 行を足し、名前と意味をここの一覧に書く。
///
/// | 引数 | 値 | 意味 |
/// |---|---|---|
/// | `-MiketaOpenFolder` | 絶対パス | 起動時にそのフォルダを開く。複数回指定でき、指定した順に開く |
/// | `-MiketaUserDefaultsPath` | 絶対パス（`.plist`） | 設定を `UserDefaults.standard` でなく、そのファイルに保存する |
/// | `-MiketaStateDirectory` | 絶対パス（ディレクトリ） | 状態の保存先のルートを Application Support の代わりにそのディレクトリにする |
/// | `-MiketaResolveShellEnvironment` | `YES` / `NO`（既定 `YES`） | `NO` ならログインシェルを実行せず、アプリの環境をシェル環境として使う |
/// | `-MiketaTrustWorkspaces` | `YES` / `NO`（既定 `NO`） | `YES` なら開くフォルダをすべて信頼済みとして扱う。確認を出さず、信頼の記録を読み書きしない |
/// | `-MiketaRecentFoldersFile` | 絶対パス（`.json`） | 最近のフォルダをユーザーの最近使った項目でなく、そのファイルに読み書きする |
/// | `-MiketaPasteboardName` | ペーストボードの名前 | パスのコピーなどで、一般のペーストボードの代わりにその名前のペーストボードに書く |
/// | `-MiketaTrashDirectory` | 絶対パス（ディレクトリ） | ゴミ箱に入れる操作で、ユーザーのゴミ箱の代わりにそのディレクトリへ移す |
/// | `-MiketaIsolateGitConfig` | `YES` / `NO`（既定 `NO`） | `YES` なら、アプリが実行する git にユーザーとシステムの git の設定を読ませない |
/// | `-MiketaClaudeExecutable` | 絶対パス | エージェントの CLI に、PATH の `claude` の代わりにその実行ファイルを使う（UI テストの偽の CLI） |
struct DebugLaunchOptions: Equatable {
    /// `-MiketaOpenFolder`: 起動時に開くフォルダ（指定した順）
    var foldersToOpen: [URL] = []
    /// `-MiketaUserDefaultsPath`: 設定の保存先のファイル
    var userDefaultsFile: URL?
    /// `-MiketaStateDirectory`: 状態の保存先のルート（設計書 7.1、7.2）
    var stateDirectory: URL?
    /// `-MiketaResolveShellEnvironment`: ログインシェルからシェル環境を取得するか。UI テストはユーザーの rc を
    /// 実行しないよう `NO` を渡す（設計書 4.2、10.2）
    var resolvesShellEnvironment = true
    /// `-MiketaTrustWorkspaces`: 開くフォルダをすべて信頼済みとして扱う（設計書 2.2、10.2）
    var trustsAllWorkspaces = false
    /// `-MiketaRecentFoldersFile`: 最近のフォルダの読み書き先のファイル（設計書 2.2、10.2）
    var recentFoldersFile: URL?
    /// `-MiketaPasteboardName`: パスのコピー（FT-05）などで書くペーストボードの名前（設計書 10.2）
    var pasteboardName: String?
    /// `-MiketaTrashDirectory`: ゴミ箱に入れる操作（T14）で、ユーザーのゴミ箱の代わりに移すディレクトリ（設計書 3.5、10.2）
    var trashDirectory: URL?
    /// `-MiketaIsolateGitConfig`: アプリが実行する git に `GIT_CONFIG_GLOBAL=/dev/null` と `GIT_CONFIG_NOSYSTEM=1` を渡す
    /// （T34。設計書 10.2）
    var isolatesGitConfig = false
    /// `-MiketaClaudeExecutable`: `claude` の代わりに起動する実行ファイル（T64。設計書 6.7、10.2）。UI テストが偽の CLI
    /// （`FakeAgentCLI`）を渡し、ユーザーの `claude` を起動しない
    var claudeExecutable: URL?

    /// すべて既定値（何も指定しない）の起動引数。
    init() {}

    /// 現在のプロセスの起動引数。Release ビルドでは常に既定値を返す。
    static func current() -> DebugLaunchOptions {
        #if DEBUG
        DebugLaunchOptions(arguments: ProcessInfo.processInfo.arguments)
        #else
        DebugLaunchOptions()
        #endif
    }

    #if DEBUG
    /// 起動引数の列を解釈する。知らない引数は無視し、値のない末尾の引数も無視する。
    init(arguments: [String]) {
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let name = arguments[index]
            guard let parse = Self.parsers[name], index + 1 < arguments.endIndex else {
                index += 1
                continue
            }
            let value = arguments[index + 1]
            if !parse(&self, value) {
                Self.logger.error("Ignored invalid value for launch argument \(name, privacy: .public)")
            }
            index += 2
        }
    }

    /// 引数の名前から、値を解釈して自分に反映する処理への対応。値が不正なら false を返す。
    private static let parsers: [String: (inout DebugLaunchOptions, String) -> Bool] = [
        "-MiketaOpenFolder": { options, value in
            guard let url = absoluteFileURL(value, isDirectory: true) else { return false }
            options.foldersToOpen.append(url)
            return true
        },
        "-MiketaUserDefaultsPath": { options, value in
            guard let url = absoluteFileURL(value, isDirectory: false) else { return false }
            options.userDefaultsFile = url
            return true
        },
        "-MiketaStateDirectory": { options, value in
            guard let url = absoluteFileURL(value, isDirectory: true) else { return false }
            options.stateDirectory = url
            return true
        },
        "-MiketaResolveShellEnvironment": { options, value in
            guard let flag = boolean(value) else { return false }
            options.resolvesShellEnvironment = flag
            return true
        },
        "-MiketaTrustWorkspaces": { options, value in
            guard let flag = boolean(value) else { return false }
            options.trustsAllWorkspaces = flag
            return true
        },
        "-MiketaRecentFoldersFile": { options, value in
            guard let url = absoluteFileURL(value, isDirectory: false) else { return false }
            options.recentFoldersFile = url
            return true
        },
        "-MiketaPasteboardName": { options, value in
            guard !value.isEmpty else { return false }
            options.pasteboardName = value
            return true
        },
        "-MiketaTrashDirectory": { options, value in
            guard let url = absoluteFileURL(value, isDirectory: true) else { return false }
            options.trashDirectory = url
            return true
        },
        "-MiketaIsolateGitConfig": { options, value in
            guard let flag = boolean(value) else { return false }
            options.isolatesGitConfig = flag
            return true
        },
        "-MiketaClaudeExecutable": { options, value in
            guard let url = absoluteFileURL(value, isDirectory: false) else { return false }
            options.claudeExecutable = url
            return true
        },
    ]

    /// 真偽値は `YES` か `NO` だけを受け付ける（UserDefaults の引数ドメインと同じ書き方）。
    private static func boolean(_ value: String) -> Bool? {
        switch value {
        case "YES": true
        case "NO": false
        default: nil
        }
    }

    /// 絶対パスだけを受け付ける。相対パスは作業ディレクトリに依存するので受け付けない。
    private static func absoluteFileURL(_ path: String, isDirectory: Bool) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        return URL(filePath: path, directoryHint: isDirectory ? .isDirectory : .notDirectory)
    }

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "App.launch")
    #endif
}
