import Foundation
import GitCLI
import GitKit
import ProcessKit
import WorkspaceKit

/// ローカルのホストが git を実行するための設定（設計 3.5）
public struct LocalGitConfiguration: Sendable {
    /// 解決済みのシェル環境（設計 4.2）。git を探す PATH と、git に渡す環境の元
    public var shellEnvironment: ShellEnvironment
    /// 設定の git のパス（SET-05）を読む。nil なら探す（設計 4.3）。開くたびに呼ぶので、設定を変えた後に開くと新しいパスで探す（T52）
    public var gitOverride: @Sendable () async -> URL?
    /// git の実行の設定。`environmentOverrides` でユーザーの git の設定を隔離する（設計 10.2 の `-MiketaIsolateGitConfig`）
    public var executor: GitRepositoryExecutor.Configuration
    public var runner: any ProcessRunning
    public var locator: ExecutableLocator

    public init(
        shellEnvironment: ShellEnvironment,
        gitOverride: @escaping @Sendable () async -> URL? = { nil },
        executor: GitRepositoryExecutor.Configuration = .init(),
        runner: any ProcessRunning = ProcessRunner(),
        locator: ExecutableLocator = ExecutableLocator()
    ) {
        self.shellEnvironment = shellEnvironment
        self.gitOverride = gitOverride
        self.executor = executor
        self.runner = runner
        self.locator = locator
    }
}

/// `GitRepositoryOpening` の実装（設計 3.5）
extension LocalWorkspaceHost {
    /// ルートで `git init` を実行する（仕様 GIT-10。T37）
    @concurrent
    public func initializeGitRepository(_ access: TrustedGitAccess) async throws {
        guard let configuration = gitConfiguration else {
            throw GitError.gitNotFound(nil)
        }
        let environment = try await configuration.shellEnvironment.resolved().environment
        let located = try await GitRepositoryExecutor.locateGit(
            override: await configuration.gitOverride(),
            environment: environment,
            locator: configuration.locator
        )
        try await GitRepository.initialize(
            folder: rootURL,
            git: located.url,
            environment: environment,
            runner: configuration.runner,
            configuration: configuration.executor
        )
    }

    /// シェル環境を待ち、git を探して版を確かめ、ルートを含むリポジトリを開く。結果はキャッシュしない
    @concurrent
    public func openGitRepository(_ access: TrustedGitAccess) async throws -> GitRepositoryAvailability {
        guard let configuration = gitConfiguration else {
            throw GitError.gitNotFound(nil)
        }
        let environment = try await configuration.shellEnvironment.resolved().environment
        let located = try await GitRepositoryExecutor.locateGit(
            override: await configuration.gitOverride(),
            environment: environment,
            locator: configuration.locator
        )
        guard let repository = try await GitRepository.open(
            folder: rootURL,
            git: located.url,
            environment: environment,
            runner: configuration.runner,
            configuration: configuration.executor,
            snapshotConfiguration: GitSnapshotStore.Configuration(excludeFile: snapshotExcludeFile)
        ) else {
            return .notRepository
        }
        return .repository(repository, repository.location)
    }
}
