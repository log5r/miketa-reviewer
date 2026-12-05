import Foundation
import GitCLI
@testable import MiketaReviewer
import Synchronization
import Testing

/// 「Git」のペインに出す、解決した git（T52。設計書 2.3。仕様 SET-05）。git は実行せず、探し方を差し替える
@MainActor
struct GitExecutableStatusTests {
    /// 呼ばれた手動指定を残し、決めた結果を返す探し方
    private final class FakeLocator: Sendable {
        private let state = Mutex<(calls: [URL?], result: Result<GitExecutableStatus.Located, GitError>)>(
            ([], .success(GitExecutableStatus.Located(url: URL(filePath: "/usr/bin/git"), version: "git version 2.50.1")))
        )

        var calls: [URL?] { state.withLock { $0.calls } }

        func setResult(_ result: Result<GitExecutableStatus.Located, GitError>) {
            state.withLock { $0.result = result }
        }

        var locate: GitExecutableStatus.Locate {
            { override in
                let result = self.state.withLock { state in
                    state.calls.append(override)
                    return state.result
                }
                return try result.get()
            }
        }
    }

    private let locator = FakeLocator()

    /// 作っただけでは探さない（設定ウィンドウを開いただけでは git を実行しない）。`refresh()` で探して、パスと版を出す
    @Test func locatesOnlyWhenAsked() async {
        let settings = EditorTestSupport.makeSettings()
        let status = GitExecutableStatus(settings: settings, locate: locator.locate)
        await Task.yield()
        #expect(locator.calls.isEmpty)
        #expect(status.state == .locating)

        status.refresh()
        await status.waitUntilLocated()
        #expect(locator.calls == [nil])
        #expect(status.state == .found(path: "/usr/bin/git", version: "git version 2.50.1"))
    }

    /// 手動指定を変えると、その指定で探し直す。戻すと探す
    @Test func changingThePathLocatesAgain() async {
        let settings = EditorTestSupport.makeSettings()
        let status = GitExecutableStatus(settings: settings, locate: locator.locate)
        status.refresh()
        await status.waitUntilLocated()

        settings.gitExecutablePath = URL(filePath: "/bin/sh")
        await yieldUntil { locator.calls.count == 2 }
        await status.waitUntilLocated()
        #expect(locator.calls == [nil, URL(filePath: "/bin/sh")])

        settings.gitExecutablePath = nil
        await yieldUntil { locator.calls.count == 3 }
        #expect(locator.calls.last == .some(nil))
    }

    /// 使えなければ理由を出す。古い git は見つけた版と最低版を示す
    @Test func failureShowsTheReason() async {
        let settings = EditorTestSupport.makeSettings()
        let status = GitExecutableStatus(settings: settings, locate: locator.locate)
        locator.setResult(.failure(.gitUnsupported(URL(filePath: "/usr/local/bin/git"), version: "git version 2.30.1")))
        status.refresh()
        await status.waitUntilLocated()

        guard case .failed(let reason) = status.state else {
            Issue.record("理由が出ていない: \(status.state)")
            return
        }
        #expect(reason.contains("2.30.1"))
        #expect(reason.contains(GitVersion.minimum.description))
    }

    /// 理由の文は、見つからない、実行できない、古いで違い、パスがあれば含む
    @Test func reasonsAreDistinct() {
        let missing = GitExecutableStatus.reason(for: GitError.gitNotFound(URL(filePath: "/opt/git")))
        let notInstalled = GitExecutableStatus.reason(for: GitError.gitNotFound(nil))
        let notRunnable = GitExecutableStatus.reason(for: GitError.gitNotRunnable(URL(filePath: "/opt/git")))
        let unsupported = GitExecutableStatus.reason(for: GitError.gitUnsupported(URL(filePath: "/opt/git"), version: nil))
        #expect(Set([missing, notInstalled, notRunnable, unsupported]).count == 4)
        #expect(missing.contains("/opt/git"))
        #expect(notRunnable.contains("/opt/git"))
    }

    /// 同じ指定で探し直す間は、前の結果を出したまま（ペインを出すたびにちらつかない）
    @Test func refreshingTheSamePathKeepsTheResult() async {
        let settings = EditorTestSupport.makeSettings()
        let status = GitExecutableStatus(settings: settings, locate: locator.locate)
        status.refresh()
        await status.waitUntilLocated()

        status.refresh()
        #expect(status.state == .found(path: "/usr/bin/git", version: "git version 2.50.1"))
        await status.waitUntilLocated()
        #expect(locator.calls.count == 2)
    }
}
