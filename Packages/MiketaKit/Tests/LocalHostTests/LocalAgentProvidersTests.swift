import AgentClaudeCode
import AgentKit
import Foundation
import LocalHost
import ProcessKit
import Testing

/// ローカルのホストでのプロバイダの組み立て（設計書 6.7。T59）
struct LocalAgentProvidersTests {
    /// 一時ディレクトリに、版を出すだけの偽の `claude` を置く
    private static func makeFakeClaude(version: String) throws -> URL {
        let directory = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "LocalAgentProviders-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let claude = directory.appending(path: "claude")
        try "#!/bin/sh\necho '\(version)'\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path(percentEncoded: false))
        return directory
    }

    @Test func claudeIsFoundOnTheShellPath() async throws {
        let directory = try Self.makeFakeClaude(version: "2.1.337 (Claude Code)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ProcessEnvironment(["PATH": "\(directory.path(percentEncoded: false)):/usr/bin:/bin", "HOME": NSHomeDirectory()])
        let provider = ClaudeCodeProvider.local(LocalAgentConfiguration(shellEnvironment: ShellEnvironment(fixed: environment)))

        let located = try #require(try await provider.configuration.locate())
        #expect(located.url.lastPathComponent == "claude")
        #expect(located.version == AgentVersion([2, 1, 337]))
        // 解決済みのシェル環境をそのまま渡す（LANG は補わない）
        #expect(located.environment == environment)

        let detection = await provider.detect()
        #expect(detection.provider == .claudeCode)
        #expect(detection.version == AgentVersion([2, 1, 337]))
    }

    @Test func overrideWinsAndMissingClaudeIsNil() async throws {
        let directory = try Self.makeFakeClaude(version: "2.1.400")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ProcessEnvironment(["PATH": "/usr/bin:/bin"])
        let missing = ClaudeCodeProvider.local(LocalAgentConfiguration(shellEnvironment: ShellEnvironment(fixed: environment)))
        #expect(try await missing.configuration.locate() == nil)

        let override = directory.appending(path: "claude")
        let provider = ClaudeCodeProvider.local(LocalAgentConfiguration(
            shellEnvironment: ShellEnvironment(fixed: environment),
            claudeOverride: { override }
        ))
        let located = try #require(try await provider.configuration.locate())
        #expect(located.url == override)
        #expect(located.version == AgentVersion([2, 1, 400]))
    }
}
