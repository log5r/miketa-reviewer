import AgentClaudeCode
import AgentKit
import Foundation
import LocalHost
import ProcessKit
import Testing
import WorkspaceKit

/// ローカルのホストでのプロバイダの組み立てと、`claude` の検出（設計書 6.7、6.8。T59、T60）。
/// 一時ディレクトリに置いた偽の `claude`（シェルスクリプト）を使う
struct LocalAgentProvidersTests {
    /// 偽の `claude`。`--version` と `auth status` に、指定の出力と終了コードで応える
    struct FakeClaude {
        var version = "2.1.337 (Claude Code)"
        var versionDelay = 0
        var authOutput = #"{"loggedIn":true,"authMethod":"claude.ai","email":"user@example.com"}"#
        var authExitCode: Int32 = 0
        var authDelay = 0

        func install() throws -> URL {
            let directory = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
                .appending(path: "LocalAgentProviders-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let claude = directory.appending(path: "claude")
            let script = """
                #!/bin/sh
                if [ "$1" = "--version" ]; then
                  sleep \(versionDelay)
                  echo '\(version)'
                  exit 0
                fi
                if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
                  sleep \(authDelay)
                  echo '\(authOutput)'
                  exit \(authExitCode)
                fi
                exit 2

                """
            try script.write(to: claude, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path(percentEncoded: false))
            return directory
        }
    }

    private static func provider(
        path: String,
        override: URL? = nil,
        versionTimeout: Duration = .seconds(5),
        authStatusTimeout: Duration = .seconds(10)
    ) -> ClaudeCodeProvider {
        var locatorConfiguration = ExecutableLocator.Configuration()
        locatorConfiguration.versionTimeout = versionTimeout
        let environment = ProcessEnvironment(["PATH": path, "HOME": NSHomeDirectory()])
        return ClaudeCodeProvider.local(LocalAgentConfiguration(
            shellEnvironment: ShellEnvironment(fixed: environment),
            claudeOverride: { override },
            locator: ExecutableLocator(configuration: locatorConfiguration),
            authStatusTimeout: authStatusTimeout
        ))
    }

    private static func searchPath(_ directory: URL) -> String {
        "\(directory.path(percentEncoded: false)):/usr/bin:/bin"
    }

    // MARK: 組み立て（T59）

    @Test func claudeIsFoundOnTheShellPath() async throws {
        let directory = try FakeClaude().install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ProcessEnvironment(["PATH": Self.searchPath(directory), "HOME": NSHomeDirectory()])
        let provider = ClaudeCodeProvider.local(LocalAgentConfiguration(shellEnvironment: ShellEnvironment(fixed: environment)))

        let located = try #require(try await provider.configuration.locate())
        #expect(located.url.lastPathComponent == "claude")
        #expect(located.version == AgentVersion([2, 1, 337]))
        #expect(located.source == .path)
        // 解決済みのシェル環境をそのまま渡す（LANG は補わない）
        #expect(located.environment == environment)
    }

    // MARK: 検出（T60）

    @Test func loggedInVerifiedVersionIsUsable() async throws {
        let directory = try FakeClaude().install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let detection = await Self.provider(path: Self.searchPath(directory)).detect()
        #expect(detection.provider == .claudeCode)
        #expect(detection.executable?.lastPathComponent == "claude")
        #expect(detection.source == .path)
        #expect(detection.version == AgentVersion([2, 1, 337]))
        #expect(detection.compatibility == .verified)
        #expect(detection.login == .loggedIn)
        #expect(detection.problem == nil)
        #expect(detection.isUsable)
    }

    @Test func missingClaudeIsNotFound() async throws {
        let detection = await Self.provider(path: "/usr/bin:/bin").detect()
        #expect(detection.executable == nil)
        #expect(detection.problem == .notFound)
    }

    @Test func olderThanTheMinimumIsNotUsable() async throws {
        let directory = try FakeClaude(version: "2.0.14 (Claude Code)").install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let detection = await Self.provider(path: Self.searchPath(directory)).detect()
        #expect(detection.problem == .tooOld(installed: AgentVersion([2, 0, 14]), minimum: ClaudeCodeCompatibility.minimumVersion))
    }

    @Test func newerThanVerifiedIsUsableWithAWarning() async throws {
        let directory = try FakeClaude(version: "2.9.0 (Claude Code)").install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let detection = await Self.provider(path: Self.searchPath(directory)).detect()
        #expect(detection.compatibility == .newerThanVerified(verifiedUpTo: ClaudeCodeCompatibility.verifiedUpTo))
        #expect(detection.isUsable)
    }

    @Test func notLoggedInIsReported() async throws {
        let directory = try FakeClaude(authOutput: #"{"loggedIn":false}"#, authExitCode: 1).install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let detection = await Self.provider(path: Self.searchPath(directory)).detect()
        #expect(detection.login == .notLoggedIn)
        #expect(detection.problem == .notLoggedIn)
    }

    @Test func versionTimeoutMakesTheVersionUnknown() async throws {
        let directory = try FakeClaude(versionDelay: 5).install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let detection = await Self.provider(path: Self.searchPath(directory), versionTimeout: .milliseconds(300)).detect()
        #expect(detection.executable != nil)
        #expect(detection.version == nil)
        #expect(detection.problem == .versionUnknown)
    }

    @Test func authStatusTimeoutMakesTheLoginUnknown() async throws {
        let directory = try FakeClaude(authDelay: 5).install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let detection = await Self.provider(path: Self.searchPath(directory), authStatusTimeout: .milliseconds(300)).detect()
        #expect(detection.login == .unknown)
        // 確かめられなければ使ってみる（CLI がエラーを返す）
        #expect(detection.isUsable)
    }

    @Test func overrideWinsOverThePath() async throws {
        let onPath = try FakeClaude(version: "2.0.0").install()
        let overridden = try FakeClaude(version: "2.1.400").install()
        defer {
            try? FileManager.default.removeItem(at: onPath)
            try? FileManager.default.removeItem(at: overridden)
        }
        let override = overridden.appending(path: "claude")
        let detection = await Self.provider(path: Self.searchPath(onPath), override: override).detect()
        #expect(detection.executable == override)
        #expect(detection.source == .override)
        #expect(detection.version == AgentVersion([2, 1, 400]))
    }

    @Test func invalidOverridesAreReported() async throws {
        let directory = try FakeClaude().install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appending(path: "no-such-claude")
        #expect(await Self.provider(path: Self.searchPath(directory), override: missing).detect().problem
            == .invalidOverride(.overrideNotFound(missing)))

        let notExecutable = directory.appending(path: "plain.txt")
        try "text".write(to: notExecutable, atomically: true, encoding: .utf8)
        #expect(await Self.provider(path: Self.searchPath(directory), override: notExecutable).detect().problem
            == .invalidOverride(.overrideNotRunnable(notExecutable)))
    }

    // MARK: ホストの口（T63）

    /// エージェントの設定を渡したホストだけが Claude Code のプロバイダを返す。作業ディレクトリは正規化したルート
    @Test func hostProvidesClaudeCode() async throws {
        let directory = try FakeClaude().install()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ProcessEnvironment(["PATH": Self.searchPath(directory), "HOME": NSHomeDirectory()])
        let host = try LocalWorkspaceHost(
            folder: directory,
            agents: LocalAgentConfiguration(shellEnvironment: ShellEnvironment(fixed: environment))
        )
        #expect(host.agentWorkingDirectory == host.rootURL)
        let provider = try #require(host.agentProvider(.claudeCode))
        #expect(provider.id == .claudeCode)
        #expect(await provider.detect().isUsable)
        #expect(host.agentProvider(.codex) == nil)

        let withoutAgents = try LocalWorkspaceHost(folder: directory)
        #expect(withoutAgents.agentProvider(.claudeCode) == nil)
    }
}
