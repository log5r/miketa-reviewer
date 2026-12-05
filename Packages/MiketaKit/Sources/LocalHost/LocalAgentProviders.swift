import AgentClaudeCode
import AgentKit
import Foundation
import ProcessKit
import WorkspaceKit

/// ローカルのホストがエージェントの CLI を起動するための設定（設計書 6.7）
public struct LocalAgentConfiguration: Sendable {
    /// 解決済みのシェル環境（設計書 4.2）。CLI を探す PATH と、CLI に渡す環境の元
    public var shellEnvironment: ShellEnvironment
    /// 設定の `claude` のパス（SET-06）を読む。nil なら PATH から探す（設計書 4.3）。開始のたびに呼ぶ
    public var claudeOverride: @Sendable () async -> URL?
    public var runner: any ProcessRunning
    public var locator: ExecutableLocator
    public var timing: ClaudeCodeSession.Timing
    /// `claude auth status` のタイムアウト
    public var authStatusTimeout: Duration

    public init(
        shellEnvironment: ShellEnvironment,
        claudeOverride: @escaping @Sendable () async -> URL? = { nil },
        runner: any ProcessRunning = ProcessRunner(),
        locator: ExecutableLocator = ExecutableLocator(),
        timing: ClaudeCodeSession.Timing = .init(),
        authStatusTimeout: Duration = .seconds(10)
    ) {
        self.shellEnvironment = shellEnvironment
        self.claudeOverride = claudeOverride
        self.runner = runner
        self.locator = locator
        self.timing = timing
        self.authStatusTimeout = authStatusTimeout
    }
}

extension ClaudeCodeProvider {
    /// シェル環境を待ち、`claude` を探して起動するプロバイダ。環境は解決済みのシェル環境をそのまま渡す
    /// （`LANG` は補わない。計画 3 の D9）。結果はキャッシュせず、開始のたびに探す
    public static func local(_ configuration: LocalAgentConfiguration) -> ClaudeCodeProvider {
        ClaudeCodeProvider(configuration: Configuration(
            locate: {
                let environment = try await configuration.shellEnvironment.resolved().environment
                guard let located = try await configuration.locator.locate(
                    name: "claude",
                    override: await configuration.claudeOverride(),
                    environment: environment
                ) else { return nil }
                return ClaudeCodeExecutable(
                    url: located.url,
                    environment: environment,
                    version: located.version.flatMap(AgentVersion.init(parsing:)),
                    source: located.source == .override ? .override : .path
                )
            },
            runner: configuration.runner,
            timing: configuration.timing,
            authStatusTimeout: configuration.authStatusTimeout,
            projectsDirectory: {
                // 解決済みのシェル環境の CLAUDE_CONFIG_DIR を見る。環境を解決できなければ、このプロセスの環境で決める
                let environment = (try? await configuration.shellEnvironment.resolved().environment)
                    ?? ProcessEnvironment(ProcessInfo.processInfo.environment)
                return ClaudeCodeSessionFiles.projectsDirectory(
                    environment: environment,
                    home: FileManager.default.homeDirectoryForCurrentUser
                )
            }
        ))
    }
}

// MARK: - ホストの口（T63）

extension LocalWorkspaceHost: AgentHosting {
    /// ワークスペースのフォルダ（正規化したルート）
    public var agentWorkingDirectory: URL {
        rootURL
    }

    /// Claude Code だけを返す（Codex はフェーズ 4）。エージェントの設定がなければ nil
    public func agentProvider(_ id: AgentProviderID) -> (any AgentProvider)? {
        guard let agentConfiguration, id == .claudeCode else { return nil }
        return ClaudeCodeProvider.local(agentConfiguration)
    }
}
