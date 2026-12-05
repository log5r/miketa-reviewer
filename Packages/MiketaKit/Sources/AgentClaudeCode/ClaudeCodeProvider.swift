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
    /// 見つけた方法
    public var source: AgentDetection.Source?

    public init(url: URL, environment: ProcessEnvironment, version: AgentVersion?, source: AgentDetection.Source? = nil) {
        self.url = url
        self.environment = environment
        self.version = version
        self.source = source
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
        /// `claude auth status` のタイムアウト。超えたらログインの状態は `unknown`
        public var authStatusTimeout: Duration
        /// `claude auth status` の作業ディレクトリ
        public var utilityDirectory: URL
        /// CLI がセッションを保存するディレクトリ（外部のセッションの一覧。T69）。nil なら一覧は空
        public var projectsDirectory: @Sendable () async -> URL?

        public init(
            locate: @escaping @Sendable () async throws -> ClaudeCodeExecutable?,
            runner: any ProcessRunning = ProcessRunner(),
            timing: ClaudeCodeSession.Timing = .init(),
            limits: LaunchLimits = .standard,
            authStatusTimeout: Duration = .seconds(10),
            utilityDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
            projectsDirectory: @escaping @Sendable () async -> URL? = { nil }
        ) {
            self.locate = locate
            self.runner = runner
            self.timing = timing
            self.limits = limits
            self.authStatusTimeout = authStatusTimeout
            self.utilityDirectory = utilityDirectory
            self.projectsDirectory = projectsDirectory
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public var id: AgentProviderID { .claudeCode }

    /// 探して、版を範囲と比べ、ログインの状態を調べる（設計書 6.8）。結果はキャッシュしない
    public func detect() async -> AgentDetection {
        let executable: ClaudeCodeExecutable?
        do {
            executable = try await configuration.locate()
        } catch {
            return AgentDetection(
                provider: id,
                executable: nil,
                source: nil,
                version: nil,
                compatibility: .unknown,
                login: .unknown,
                locateFailure: Self.locateFailure(error)
            )
        }
        guard let executable else {
            return AgentDetection(provider: id, executable: nil, source: nil, version: nil, compatibility: .unknown, login: .unknown)
        }
        return AgentDetection(
            provider: id,
            executable: executable.url,
            source: executable.source,
            version: executable.version,
            compatibility: ClaudeCodeCompatibility.evaluate(executable.version),
            login: await loginState(executable)
        )
    }

    static func locateFailure(_ error: any Error) -> AgentDetection.LocateFailure {
        switch error as? ProcessError {
        case .executableNotFound(let url): .overrideNotFound(url)
        case .executableNotRunnable(let url): .overrideNotRunnable(url)
        default: .failed
        }
    }

    /// `claude auth status` を実行して、ログインの状態を読む。出力はログに出さない
    private func loginState(_ executable: ClaudeCodeExecutable) async -> AgentDetection.LoginState {
        let spec = CommandSpec(
            executable: executable.url,
            arguments: ["auth", "status"],
            environment: executable.environment,
            workingDirectory: configuration.utilityDirectory
        )
        guard let result = try? await configuration.runner.run(spec, limits: .standard, timeout: configuration.authStatusTimeout),
              case .exited(let code) = result.status else {
            return .unknown
        }
        return ClaudeCodeAuthStatus.loginState(exitCode: code, standardOutput: result.standardOutput)
    }

    /// 作業ディレクトリのセッションの一覧（CLI の内部ファイルを読む最善努力。T69。設計書 6.7）。新しい順
    public func listSessions(cwd: URL) async throws -> [AgentSessionSummary] {
        guard let directory = await configuration.projectsDirectory() else { return [] }
        return await ClaudeCodeSessionFiles.summaries(projectsDirectory: directory, cwd: cwd)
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
        // 最低版より古い版は使わない（AG-22）。版が分からなければ起動してみる
        if case .tooOld(let minimum) = ClaudeCodeCompatibility.evaluate(executable.version), let version = executable.version {
            throw ClaudeCodeSessionError.versionTooOld(installed: version, minimum: minimum)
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
