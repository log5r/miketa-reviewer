import AgentKit
import Foundation
import ProcessKit

/// 起動に使う `claude`（設計書 6.7）。探索は呼び出し側（`LocalHost`）が行う
public struct ClaudeCodeExecutable: Sendable, Hashable {
    /// 実行ファイルの絶対パス
    public var url: URL
    /// 子プロセスに渡す環境（解決済みのシェル環境。設計書 4.2）
    public var environment: ProcessEnvironment
    /// `--version` から読んだ版。読めなければ nil
    public var version: AgentVersion?

    public init(url: URL, environment: ProcessEnvironment, version: AgentVersion?) {
        self.url = url
        self.environment = environment
        self.version = version
    }
}

/// Claude Code のプロバイダ（設計書 6.7）
public struct ClaudeCodeProvider: AgentProvider {
    public struct Configuration: Sendable {
        /// `claude` を探す。見つからなければ nil。手動指定の誤りなどは投げる。開始と再開のたびに呼ぶ
        public var locate: @Sendable () async throws -> ClaudeCodeExecutable?
        public var runner: any ProcessRunning
        public var timing: ClaudeCodeSession.Timing
        public var limits: LaunchLimits

        public init(
            locate: @escaping @Sendable () async throws -> ClaudeCodeExecutable?,
            runner: any ProcessRunning = ProcessRunner(),
            timing: ClaudeCodeSession.Timing = .init(),
            limits: LaunchLimits = .standard
        ) {
            self.locate = locate
            self.runner = runner
            self.timing = timing
            self.limits = limits
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public var id: AgentProviderID { .claudeCode }

    /// 見つけた実行ファイルと版だけを返す。対応範囲との比較とログインの状態は T60 で作る
    public func detect() async -> AgentDetection {
        let executable = try? await configuration.locate()
        return AgentDetection(
            provider: id,
            executable: executable?.url,
            source: nil,
            version: executable?.version,
            compatibility: .unknown,
            login: .unknown
        )
    }

    /// 外部のセッションの一覧は T69 で作る
    public func listSessions(cwd: URL) async throws -> [AgentSessionSummary] {
        []
    }

    public func startSession(_ config: AgentSessionConfig) async throws -> any AgentSession {
        let id = AgentSessionID(UUID().uuidString.lowercased())
        return try await launch(id: id, config: config, resume: false)
    }

    public func resumeSession(_ id: AgentSessionID, config: AgentSessionConfig) async throws -> any AgentSession {
        try await launch(id: id, config: config, resume: true)
    }

    /// 起動引数の指定を作る。思考のフラグは、版が分かって `thinkingDisplayMinimumVersion` 以上のときだけ付ける
    static func launchOptions(
        id: AgentSessionID,
        config: AgentSessionConfig,
        resume: Bool,
        version: AgentVersion?
    ) -> ClaudeCodeLaunchOptions {
        ClaudeCodeLaunchOptions(
            mode: config.mode,
            model: config.model,
            effort: config.effort,
            resume: resume ? id : nil,
            sessionID: resume ? nil : id,
            showsThinking: version.map { $0 >= ClaudeCodeCodec.thinkingDisplayMinimumVersion } ?? false
        )
    }

    private func launch(id: AgentSessionID, config: AgentSessionConfig, resume: Bool) async throws -> ClaudeCodeSession {
        guard let executable = try await configuration.locate() else {
            throw ClaudeCodeSessionError.executableNotFound
        }
        let options = Self.launchOptions(id: id, config: config, resume: resume, version: executable.version)
        let spec = CommandSpec(
            executable: executable.url,
            arguments: ClaudeCodeCodec.arguments(options),
            environment: executable.environment,
            workingDirectory: config.workingDirectory
        )
        let process = try await configuration.runner.launch(spec, limits: configuration.limits)
        return try await ClaudeCodeSession.start(id: id, process: process, options: options, timing: configuration.timing)
    }
}
