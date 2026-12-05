import AppKit
import Foundation
import GitCLI
import LocalHost
@testable import MiketaReviewer
import ProcessKit
import Testing
import WorkspaceKit

/// DEBUG ビルドの起動引数と、起動のしかたによる設定（設計書 10.2）。
@MainActor
struct AppLaunchConfigurationTests {
    // MARK: - 起動引数の解釈

    @Test func emptyArgumentsGiveDefaults() {
        let options = DebugLaunchOptions(arguments: ["/path/to/MiketaReviewer"])
        #expect(options == DebugLaunchOptions())
        #expect(options.foldersToOpen.isEmpty)
        #expect(options.userDefaultsFile == nil)
        #expect(options.stateDirectory == nil)
        #expect(options.resolvesShellEnvironment)
        #expect(!options.trustsAllWorkspaces)
    }

    @Test func openFolderCanBeRepeatedAndKeepsOrder() {
        let options = DebugLaunchOptions(arguments: [
            "/path/to/MiketaReviewer",
            "-MiketaOpenFolder", "/tmp/A",
            "-ApplePersistenceIgnoreState", "YES",
            "-MiketaOpenFolder", "/tmp/B/",
        ])
        #expect(options.foldersToOpen.map { $0.path(percentEncoded: false) } == ["/tmp/A/", "/tmp/B/"])
        #expect(options.foldersToOpen.allSatisfy { $0.hasDirectoryPath })
    }

    @Test func userDefaultsPath() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaUserDefaultsPath", "/tmp/Test/UserDefaults.plist"])
        #expect(options.userDefaultsFile == URL(filePath: "/tmp/Test/UserDefaults.plist", directoryHint: .notDirectory))
    }

    @Test func stateDirectory() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaStateDirectory", "/tmp/Test/State"])
        #expect(options.stateDirectory == URL(filePath: "/tmp/Test/State", directoryHint: .isDirectory))
        #expect(options.stateDirectory?.hasDirectoryPath == true)
    }

    @Test func trustWorkspacesTakesYesOrNo() {
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaTrustWorkspaces", "YES"]).trustsAllWorkspaces)
        #expect(!DebugLaunchOptions(arguments: ["app", "-MiketaTrustWorkspaces", "NO"]).trustsAllWorkspaces)
        // YES / NO 以外は受け付けない（信頼済みに倒さない）
        for value in ["yes", "1", "true", ""] {
            #expect(!DebugLaunchOptions(arguments: ["app", "-MiketaTrustWorkspaces", value]).trustsAllWorkspaces, "\(value)")
        }
    }

    @Test func pasteboardName() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaPasteboardName", "MiketaReviewerUITests-1234"])
        #expect(options.pasteboardName == "MiketaReviewerUITests-1234")
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaPasteboardName", ""]).pasteboardName == nil)
    }

    /// ゴミ箱の代わりのディレクトリ（T14）。絶対パスだけを受け付け、指定がなければユーザーのゴミ箱（nil）
    @Test func trashDirectory() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaTrashDirectory", "/tmp/Test/Trash"])
        #expect(options.trashDirectory == URL(filePath: "/tmp/Test/Trash", directoryHint: .isDirectory))
        #expect(AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options).trashDirectory == options.trashDirectory)
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaTrashDirectory", "Trash"]).trashDirectory == nil)
        #expect(AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions()).trashDirectory == nil)
    }

    /// パスのコピー（FT-05）は、起動引数の名前のペーストボードに書く。テストのホストでは使い捨てのペーストボード
    @MainActor
    @Test func fileCommandsUseTheNamedPasteboard() {
        var options = DebugLaunchOptions()
        options.pasteboardName = "MiketaReviewerTests-\(UUID().uuidString)"
        let named = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options).makeFileCommandEnvironment()
        let host = AppLaunchConfiguration(isUnitTestHost: true, debugOptions: DebugLaunchOptions()).makeFileCommandEnvironment()
        let normal = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions()).makeFileCommandEnvironment()
        defer {
            named.pasteboard.releaseGlobally()
            host.pasteboard.releaseGlobally()
        }

        #expect(named.pasteboard.name.rawValue == options.pasteboardName)
        #expect(host.pasteboard.name != NSPasteboard.Name.general)
        #expect(normal.pasteboard.name == NSPasteboard.Name.general)
    }

    @Test func pathWithSpacesAndNonASCIICharacters() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaOpenFolder", "/tmp/My Project/日本語"])
        #expect(options.foldersToOpen.first?.lastPathComponent == "日本語")
    }

    @Test func ignoresRelativePaths() {
        let options = DebugLaunchOptions(arguments: [
            "app", "-MiketaOpenFolder", "relative/folder", "-MiketaUserDefaultsPath", "defaults.plist",
            "-MiketaStateDirectory", "State",
        ])
        #expect(options == DebugLaunchOptions())
    }

    @Test func ignoresTrailingNameWithoutValue() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaOpenFolder", "/tmp/A", "-MiketaOpenFolder"])
        #expect(options.foldersToOpen.count == 1)
    }

    @Test func valueIsNotReadAsAnotherName() {
        // 値の位置にある文字列は、引数の名前と同じでも値として扱う
        let options = DebugLaunchOptions(arguments: ["app", "-Unknown", "-MiketaOpenFolder", "/tmp/A"])
        #expect(options.foldersToOpen.map(\.lastPathComponent) == ["A"])
    }

    @Test func resolveShellEnvironmentAcceptsOnlyYesOrNo() {
        #expect(!DebugLaunchOptions(arguments: ["app", "-MiketaResolveShellEnvironment", "NO"]).resolvesShellEnvironment)
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaResolveShellEnvironment", "YES"]).resolvesShellEnvironment)
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaResolveShellEnvironment", "no"]).resolvesShellEnvironment)
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaResolveShellEnvironment", "0"]).resolvesShellEnvironment)
    }

    // MARK: - 起動のしかた

    @Test func detectsUnitTestHostFromEnvironment() {
        #expect(AppLaunchConfiguration.isUnitTestHost(environment: ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]))
        #expect(!AppLaunchConfiguration.isUnitTestHost(environment: [:]))
    }

    @Test func unitTestHostIgnoresFoldersToOpen() {
        var options = DebugLaunchOptions()
        options.foldersToOpen = [URL(filePath: "/tmp/A", directoryHint: .isDirectory)]

        let host = AppLaunchConfiguration(isUnitTestHost: true, debugOptions: options)
        let normal = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options)

        #expect(host.foldersToOpenAtLaunch.isEmpty)
        #expect(normal.foldersToOpenAtLaunch == options.foldersToOpen)
    }

    /// テストのホストと `-MiketaResolveShellEnvironment NO` では、ログインシェルを実行せず、渡した環境で固定する
    @Test func shellEnvironmentIsFixedForTests() async throws {
        var options = DebugLaunchOptions()
        options.resolvesShellEnvironment = false
        let environment = ["PATH": "/fixed/bin", "HOME": "/fixed/home"]

        for configuration in [
            AppLaunchConfiguration(isUnitTestHost: true, debugOptions: DebugLaunchOptions()),
            AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options),
        ] {
            let shellEnvironment = configuration.makeShellEnvironment(environment: environment)
            #expect(shellEnvironment.latest?.source == .fixed)
            let resolved = try await shellEnvironment.resolved()
            #expect(resolved.environment.variables == environment)
        }
    }

    /// `-MiketaIsolateGitConfig YES` のときだけ、アプリが実行する git にユーザーとシステムの設定を読ませない（T34）
    @Test func isolateGitConfigTakesYesOrNo() {
        #expect(!DebugLaunchOptions().isolatesGitConfig)
        #expect(DebugLaunchOptions(arguments: ["app", "-MiketaIsolateGitConfig", "YES"]).isolatesGitConfig)
        #expect(!DebugLaunchOptions(arguments: ["app", "-MiketaIsolateGitConfig", "NO"]).isolatesGitConfig)
        #expect(!DebugLaunchOptions(arguments: ["app", "-MiketaIsolateGitConfig", "1"]).isolatesGitConfig)
    }

    @Test func gitConfigurationIsolatesOnlyWithTheArgument() async {
        let shellEnvironment = ShellEnvironment(fixed: ProcessEnvironment(["PATH": "/usr/bin"]))
        let settings = EditorTestSupport.makeSettings()
        let normal = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions())
            .makeGitConfiguration(shellEnvironment: shellEnvironment, settings: settings)
        #expect(normal.executor.environmentOverrides.isEmpty)
        #expect(await normal.gitOverride() == nil)
        #expect(normal.shellEnvironment === shellEnvironment)

        let isolated = AppLaunchConfiguration(
            isUnitTestHost: false,
            debugOptions: DebugLaunchOptions(arguments: ["app", "-MiketaIsolateGitConfig", "YES"])
        ).makeGitConfiguration(shellEnvironment: shellEnvironment, settings: settings)
        #expect(isolated.executor.environmentOverrides == ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
    }

    /// 設定の git のパス（SET-05）は、ホストが開くたびに読む（T52）。変えた後に読むと新しい値になる
    @Test func gitConfigurationReadsTheSettingEachTime() async throws {
        let settings = EditorTestSupport.makeSettings()
        let configuration = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions())
            .makeGitConfiguration(shellEnvironment: ShellEnvironment(fixed: ProcessEnvironment([:])), settings: settings)
        #expect(await configuration.gitOverride() == nil)

        settings.gitExecutablePath = URL(filePath: "/bin/sh")
        #expect(await configuration.gitOverride() == URL(filePath: "/bin/sh"))
    }

    /// 通常の起動では、ログインシェルから取得する。作っただけでは取得を始めない（始めるのは AppDelegate）
    @Test func normalLaunchResolvesFromTheLoginShell() {
        let configuration = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions())
        let shellEnvironment = configuration.makeShellEnvironment()
        #expect(shellEnvironment.latest == nil)
    }

    @Test func normalLaunchUsesStandardUserDefaults() {
        let configuration = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions())
        #expect(configuration.makeUserDefaults() === UserDefaults.standard)
    }

    @Test func unitTestHostUsesSeparateUserDefaults() {
        let configuration = AppLaunchConfiguration(isUnitTestHost: true, debugOptions: DebugLaunchOptions())
        #expect(configuration.makeUserDefaults() !== UserDefaults.standard)
    }

    @Test func userDefaultsAreStoredInTheGivenFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "AppLaunchConfigurationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "UserDefaults.plist", directoryHint: .notDirectory)
        var options = DebugLaunchOptions()
        options.userDefaultsFile = file
        let key = "AppLaunchConfigurationTests.\(UUID().uuidString)"

        let defaults = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options).makeUserDefaults()
        defaults.set("value", forKey: key)
        defaults.synchronize()

        #expect(defaults !== UserDefaults.standard)
        #expect(UserDefaults.standard.object(forKey: key) == nil)
        let stored = try #require(NSDictionary(contentsOf: file))
        #expect(stored[key] as? String == "value")
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false) + ".plist"))
    }

    // MARK: - 信頼の扱い（設計書 2.2、10.2）

    private func temporaryTrustStore() -> WorkspaceTrustStore {
        WorkspaceTrustStore(storage: StateStorage(rootURL: FileManager.default.temporaryDirectory
            .appending(path: "AppLaunchConfigurationTests-\(UUID().uuidString)", directoryHint: .isDirectory)))
    }

    /// 通常の起動とテストのホストは、記録を読み、記録がなければ確認する。
    @Test(arguments: [false, true])
    func launchAsksForTrustByDefault(isUnitTestHost: Bool) {
        let configuration = AppLaunchConfiguration(isUnitTestHost: isUnitTestHost, debugOptions: DebugLaunchOptions())
        let store = temporaryTrustStore()

        guard case .ask(let policyStore, let prompter) = configuration.trustPolicy(store: store) else {
            Issue.record("Expected to ask for trust")
            return
        }
        #expect(policyStore === store)
        #expect(prompter is WorkspaceTrustAlert)
    }

    @Test func trustArgumentAssumesTrust() {
        var options = DebugLaunchOptions()
        options.trustsAllWorkspaces = true
        let configuration = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options)

        guard case .assumeTrusted = configuration.trustPolicy(store: temporaryTrustStore()) else {
            Issue.record("Expected to assume trust")
            return
        }
    }

    // MARK: - 状態の保存先（設計書 7.1、10.2）

    @Test func normalLaunchStoresStateInApplicationSupport() {
        let configuration = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: DebugLaunchOptions())
        let root = configuration.makeStateStorage().rootURL

        #expect(root == URL.applicationSupportDirectory.appending(path: "MiketaReviewer", directoryHint: .isDirectory))
        #expect(root.path(percentEncoded: false).hasSuffix("/Library/Application Support/MiketaReviewer/"))
    }

    @Test func stateDirectoryArgumentReplacesApplicationSupport() {
        var options = DebugLaunchOptions()
        options.stateDirectory = URL(filePath: "/tmp/Test/State", directoryHint: .isDirectory)

        let storage = AppLaunchConfiguration(isUnitTestHost: false, debugOptions: options).makeStateStorage()

        #expect(storage.rootURL == options.stateDirectory)
        #expect(storage.trustFileURL.path(percentEncoded: false) == "/tmp/Test/State/trust.json")
    }

    /// テストのホストは、起動引数があってもユーザーの Application Support を使わず、毎回別の一時ディレクトリを使う。
    @Test func unitTestHostUsesDisposableStateDirectory() {
        var options = DebugLaunchOptions()
        options.stateDirectory = URL(filePath: "/tmp/Test/State", directoryHint: .isDirectory)
        let configuration = AppLaunchConfiguration(isUnitTestHost: true, debugOptions: options)

        let first = configuration.makeStateStorage().rootURL
        let second = configuration.makeStateStorage().rootURL

        #expect(first != second)
        #expect(first.path(percentEncoded: false).hasPrefix(FileManager.default.temporaryDirectory.path(percentEncoded: false)))
        #expect(first != AppLaunchConfiguration.applicationSupportStateDirectory)
        #expect(first != options.stateDirectory)
        #expect(!FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))
    }
}
