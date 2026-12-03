import Foundation
import os
import ProcessKit

/// リポジトリごとに git の実行を仲介する（設計書 3.3、4.4）。
///
/// - 読み取り（`GitCommand.Access.read`）は待たずに走らせ、`GIT_OPTIONAL_LOCKS=0` を付ける。
/// - 書き込み（`.write`）は待ち行列で 1 つずつ実行する。アクターは await のところで再入するので、
///   アクターにするだけでは直列にならない。前の書き込みが終わるまで、次の書き込みは子プロセスを起動しない。
/// - 外部のプロセス（エージェントなど）が持つ `index.lock` で失敗したら、少し待ってやり直す。
public actor GitRepositoryExecutor {
    public struct Configuration: Sendable {
        /// `index.lock` で失敗したときのやり直しの回数
        public var indexLockRetryCount = 5
        /// やり直しまでの間隔
        public var indexLockRetryInterval: Duration = .milliseconds(200)
        /// 共通の環境を作った後に足す変数（設計書 4.4）。結合テストで設定を分ける（設計書 10.1）ときと、
        /// P1 の askpass（GIT-33）に使う
        public var environmentOverrides: [String: String] = [:]

        public init() {}
    }

    /// 共通の引数（設計書 4.4）。git の引数の前に置く
    static let commonArguments = ["--no-pager", "-c", "color.ui=false"]

    /// シェルの環境から除く変数（設計書 4.4）。`GIT_CONFIG_` で始まる変数も除く
    static let removedVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR",
        "GIT_CONFIG", "GIT_OPTIONAL_LOCKS",
    ]

    /// `index.lock` が残っているときの git の標準エラー（LANG を固定しているので英語）
    static let indexLockMessage = Data("index.lock': File exists".utf8)

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit",
        category: "GitCLI.exec"
    )

    /// ワークツリーのルート。git の作業ディレクトリにする
    public nonisolated let repository: URL
    /// 実行する git
    public nonisolated let git: URL
    public nonisolated let configuration: Configuration
    /// 解決済みのシェル環境（設計書 4.2）
    private nonisolated let shellEnvironment: ProcessEnvironment
    private nonisolated let runner: any ProcessRunning

    private var isWriting = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - repository: ワークツリーのルート
    ///   - git: `locateGit` で見つけた git
    ///   - environment: 解決済みのシェル環境（設計書 4.2）
    public init(
        repository: URL,
        git: URL,
        environment: ProcessEnvironment,
        runner: any ProcessRunning = ProcessRunner(),
        configuration: Configuration = Configuration()
    ) {
        self.repository = repository
        self.git = git
        shellEnvironment = environment
        self.runner = runner
        self.configuration = configuration
    }

    /// git の実行ファイルを探し、版を確かめる（設計書 4.3、4.4）。
    ///
    /// - Parameter override: 設定の git のパス（SET-05）
    /// - Throws: `GitError.gitNotFound`、`.gitNotRunnable`、`.gitUnsupported`、`CancellationError`
    public static func locateGit(
        override: URL?,
        environment: ProcessEnvironment,
        locator: ExecutableLocator = ExecutableLocator()
    ) async throws -> LocatedExecutable {
        let located: LocatedExecutable?
        do {
            located = try await locator.locate(name: "git", override: override, environment: environment)
        } catch let error as ProcessError {
            switch error {
            case .executableNotRunnable(let url):
                throw GitError.gitNotRunnable(url)
            case .executableNotFound(let url):
                throw GitError.gitNotFound(url)
            default:
                throw GitError.gitNotFound(override)
            }
        }
        guard let located else {
            logger.error("git was not found")
            throw GitError.gitNotFound(nil)
        }
        // 版を確かめられない git も、使えることを確かめられないので断る
        guard let line = located.version, let version = GitVersion(versionLine: line), version >= .minimum else {
            logger.error(
                "git is older than \(GitVersion.minimum, privacy: .public) or its version is unknown: \(located.version ?? "none", privacy: .public)"
            )
            throw GitError.gitUnsupported(located.url, version: located.version)
        }
        return located
    }

    /// git を実行する。
    ///
    /// - Returns: `acceptedExitCodes` のどれかで終わったときの結果
    /// - Throws: `GitError.commandFailed`（ほかの終了コード、シグナル）、`.processFailed`（起動の失敗、
    ///   タイムアウト、出力の上限）、`CancellationError`
    public func run(_ command: GitCommand) async throws -> GitOutput {
        switch command.access {
        case .read:
            return try await execute(command)
        case .write:
            await acquireWrite()
            defer { releaseWrite() }
            // 待っている間にキャンセルされたら、起動せずに終える
            try Task.checkCancellation()
            return try await execute(command)
        }
    }

    /// 書き込みの順番を 1 つ取ったまま、`body` の中で複数のコマンドを実行する（設計書 4.4、5.3）。
    ///
    /// `body` の中のコマンドは `WriteScope.run(_:)` で実行する。`run(_:)` で `.write` のコマンドを実行すると、
    /// 自分の順番を待って止まる。順番を待っている間にキャンセルされたら、`body` を呼ばずに `CancellationError` を投げる
    public func withWriteAccess<T: Sendable>(_ body: @Sendable (WriteScope) async throws -> T) async throws -> T {
        await acquireWrite()
        defer { releaseWrite() }
        try Task.checkCancellation()
        return try await body(WriteScope(executor: self))
    }

    /// `withWriteAccess(_:)` の中でコマンドを実行する口。順番を取り直さない
    public struct WriteScope: Sendable {
        fileprivate let executor: GitRepositoryExecutor

        public func run(_ command: GitCommand) async throws -> GitOutput {
            try await executor.execute(command)
        }
    }

    /// 共通の環境変数と引数（設計書 4.4）を加えた指定
    public nonisolated func makeSpec(for command: GitCommand) -> CommandSpec {
        CommandSpec(
            executable: git,
            arguments: Self.commonArguments + command.arguments,
            environment: Self.makeEnvironment(
                from: shellEnvironment,
                access: command.access,
                overrides: configuration.environmentOverrides,
                command: command
            ),
            workingDirectory: repository,
            standardInput: command.standardInput
        )
    }

    /// git に渡す環境（設計書 4.4）
    static func makeEnvironment(
        from shell: ProcessEnvironment,
        access: GitCommand.Access,
        overrides: [String: String] = [:],
        command: GitCommand? = nil
    ) -> ProcessEnvironment {
        var environment = shell
        environment.removeValues { removedVariables.contains($0) || $0.hasPrefix("GIT_CONFIG_") }
        environment["LANG"] = "en_US.UTF-8"
        environment["LC_ALL"] = "en_US.UTF-8"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        environment["GIT_LITERAL_PATHSPECS"] = "1"
        if access == .read {
            environment["GIT_OPTIONAL_LOCKS"] = "0"
        }
        for (name, value) in overrides {
            environment[name] = value
        }
        if let command {
            for (name, value) in command.environment {
                environment[name] = value
            }
            // 設定は GIT_CONFIG_COUNT で渡す。overrides に既にあれば番号を続ける
            if !command.configuration.isEmpty {
                var count = environment["GIT_CONFIG_COUNT"].flatMap { Int($0) } ?? 0
                for (key, value) in command.configuration {
                    environment["GIT_CONFIG_KEY_\(count)"] = key
                    environment["GIT_CONFIG_VALUE_\(count)"] = value
                    count += 1
                }
                environment["GIT_CONFIG_COUNT"] = String(count)
            }
        }
        return environment
    }

    // MARK: - 実行

    /// `index.lock` での失敗をやり直しながら実行する
    private func execute(_ command: GitCommand) async throws -> GitOutput {
        let spec = makeSpec(for: command)
        var retries = 0
        while true {
            let (result, record) = try await executeOnce(spec, command: command)
            if case .exited(let code) = result.status, command.acceptedExitCodes.contains(code) {
                return GitOutput(
                    exitCode: code,
                    standardOutput: result.standardOutput,
                    standardError: result.standardError,
                    record: record
                )
            }
            if Self.isIndexLockFailure(result), retries < configuration.indexLockRetryCount {
                retries += 1
                Self.logger.notice(
                    "index.lock exists; retrying (\(retries, privacy: .public)/\(self.configuration.indexLockRetryCount, privacy: .public))"
                )
                try await Task.sleep(for: configuration.indexLockRetryInterval)
                continue
            }
            Self.logger.error("git failed with \(String(describing: result.status), privacy: .public)")
            throw GitError.commandFailed(record)
        }
    }

    /// 1 回だけ実行し、記録を作る
    private func executeOnce(
        _ spec: CommandSpec,
        command: GitCommand
    ) async throws -> (CommandResult, CommandRecord) {
        let startedAt = Date()
        let start = ContinuousClock.now
        func record(_ result: CommandResult?) -> CommandRecord {
            let output = CommandRecord.tail(of: result?.standardOutput ?? Data())
            let error = CommandRecord.tail(of: result?.standardError ?? Data())
            return CommandRecord(
                startedAt: startedAt,
                duration: ContinuousClock.now - start,
                executable: spec.executable,
                arguments: spec.arguments,
                workingDirectory: spec.workingDirectory,
                status: result?.status,
                standardOutputTail: output.bytes,
                standardErrorTail: error.bytes,
                isStandardOutputTruncated: output.isTruncated,
                isStandardErrorTruncated: error.isTruncated || (result?.isStandardErrorTruncated ?? false),
                origin: command.origin
            )
        }

        Self.logger.debug(
            "Running git (\(String(describing: command.access), privacy: .public)) with \(spec.arguments.count, privacy: .public) arguments"
        )
        let result: CommandResult
        do {
            if let onProgress = command.onProgress {
                result = try await runner.run(
                    spec,
                    limits: command.limits,
                    timeout: command.timeout,
                    onStandardErrorLine: onProgress
                )
            } else {
                result = try await runner.run(spec, limits: command.limits, timeout: command.timeout)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProcessError {
            Self.logger.error("git could not finish: \(error.logDescription, privacy: .public)")
            throw GitError.processFailed(error, record(nil))
        } catch {
            // ProcessRunning は ProcessError と CancellationError だけを投げる。偽物が別のエラーを投げたとき
            throw GitError.processFailed(.ioFailed(errno: nil), record(nil))
        }
        let finished = record(result)
        Self.logger.debug(
            "git finished with \(String(describing: result.status), privacy: .public) in \(finished.duration, privacy: .public)"
        )
        return (result, finished)
    }

    static func isIndexLockFailure(_ result: CommandResult) -> Bool {
        result.status != .exited(0) && result.standardError.range(of: indexLockMessage) != nil
    }

    // MARK: - 書き込みの直列化

    private func acquireWrite() async {
        guard isWriting else {
            isWriting = true
            return
        }
        await withCheckedContinuation { writeWaiters.append($0) }
    }

    /// 次の書き込みに順番を渡す。待っているものがなければ空ける
    private func releaseWrite() {
        if writeWaiters.isEmpty {
            isWriting = false
        } else {
            writeWaiters.removeFirst().resume()
        }
    }
}
