import Foundation
@testable import MiketaReviewer
import Testing

/// DEBUG ビルドの起動引数と、起動のしかたによる設定（設計書 10.2）。
@MainActor
struct AppLaunchConfigurationTests {
    // MARK: - 起動引数の解釈

    @Test func emptyArgumentsGiveDefaults() {
        let options = DebugLaunchOptions(arguments: ["/path/to/MiketaReviewer"])
        #expect(options == DebugLaunchOptions())
        #expect(options.foldersToOpen.isEmpty)
        #expect(options.userDefaultsFile == nil)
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

    @Test func pathWithSpacesAndNonASCIICharacters() {
        let options = DebugLaunchOptions(arguments: ["app", "-MiketaOpenFolder", "/tmp/My Project/日本語"])
        #expect(options.foldersToOpen.first?.lastPathComponent == "日本語")
    }

    @Test func ignoresRelativePaths() {
        let options = DebugLaunchOptions(arguments: [
            "app", "-MiketaOpenFolder", "relative/folder", "-MiketaUserDefaultsPath", "defaults.plist",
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
}
