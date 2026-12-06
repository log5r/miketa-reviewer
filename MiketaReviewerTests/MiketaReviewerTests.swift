import AppKit
import Foundation
import LocalHost
@testable import MiketaReviewer
import ProcessKit
import Testing
import WorkspaceKit

/// アプリをホストにしたテストの前提を確かめる。
@MainActor
struct MiketaReviewerTests {
    /// アプリのモジュールと、アプリにリンクしたパッケージのモジュールの両方を読み込める。
    @Test func appModuleAndPackageAreLinked() throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        let session = WorkspaceSession(rootURL: root, host: try LocalWorkspaceHost(folder: root))
        #expect(session.rootURL.lastPathComponent == "tmp")
        #expect(session.watchStatus == .idle)

        let id = try WorkspaceID(folder: URL(filePath: "/tmp"))
        #expect(id == WorkspaceID(normalizedPath: "/private/tmp"))
    }

    /// アプリのアイコン（Icon Composer で作った `AppIcon.icon`）がバンドルに組み込まれている。
    @Test func appIconIsBundled() {
        let bundle = Bundle(for: AppDelegate.self)
        #expect(bundle.object(forInfoDictionaryKey: "CFBundleIconName") as? String == "AppIcon")
        #expect(bundle.url(forResource: "Assets", withExtension: "car") != nil)
        #expect(bundle.url(forResource: "AppIcon", withExtension: "icns") != nil)
    }

    /// ホストのアプリは AppKit のライフサイクル（`AppMain` と `AppDelegate`）で動いている。
    @Test func hostUsesAppDelegate() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.configuration.isUnitTestHost)
    }

    /// テストのホストでは、起動時にワークスペースのウィンドウを開かず、ユーザーの設定と前回のウィンドウの状態を使わない。
    @Test func hostDoesNotTouchUserState() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.windowManager.windowControllers.isEmpty)
        #expect(delegate.configuration.foldersToOpenAtLaunch.isEmpty)
        #expect(delegate.services.userDefaults !== UserDefaults.standard)
        #expect(UserDefaults.standard.bool(forKey: "ApplePersistenceIgnoreState"))
        // 状態の保存先はユーザーの Application Support でなく、一時ディレクトリ
        let stateRoot = delegate.stateStorage.rootURL
        #expect(delegate.windowManager.stateStorage == delegate.stateStorage)
        #expect(stateRoot != AppLaunchConfiguration.applicationSupportStateDirectory)
        #expect(stateRoot.path(percentEncoded: false).hasPrefix(FileManager.default.temporaryDirectory.path(percentEncoded: false)))
        // 信頼の記録も同じ一時ディレクトリに置く
        #expect(delegate.services.trustStore.fileURL == delegate.stateStorage.trustFileURL)
    }

    /// テストのホストでは、AppKit の復元の要求が来ても何も復元しない。完了ハンドラは呼ぶ。
    @Test func hostDoesNotRestoreWindows() async throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("/private/tmp" as NSString, forKey: WorkspaceWindowController.folderPathRestorationKey)
        archiver.finishEncoding()
        let state = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)

        let restored: Bool = await withCheckedContinuation { continuation in
            WorkspaceWindowRestoration.restoreWindow(
                withIdentifier: WorkspaceWindowController.restorationIdentifier, state: state
            ) { window, _ in
                continuation.resume(returning: window != nil)
            }
        }

        #expect(!restored)
        #expect(delegate.windowManager.windowControllers.isEmpty)
        #expect(NSApplication.shared.delegate?.applicationSupportsSecureRestorableState?(NSApplication.shared) == true)
    }

    /// テストのホストでは、ユーザーのログインシェルを実行せず、アプリの環境を解決済みのシェル環境にする（設計書 4.2、10.2）。
    @Test func hostDoesNotRunTheLoginShell() async throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        let shellEnvironment = delegate.services.shellEnvironment
        #expect(shellEnvironment.latest?.source == .fixed)
        let resolved = try await shellEnvironment.resolved()
        #expect(resolved.source == .fixed)
        #expect(resolved.environment["XCTestConfigurationFilePath"] != nil)
    }
}
