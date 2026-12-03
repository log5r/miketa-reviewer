import Darwin
import Foundation
import os

/// 見つけた実行ファイル（設計書 4.3）。
public struct LocatedExecutable: Sendable, Hashable {
    /// どこで見つけたか
    public enum Source: Sendable, Hashable {
        /// 手動指定（SET-05、SET-06）
        case override
        /// PATH から見つけた
        case searchPath
        /// PATH になく、最後に `/usr/bin/git`（xcselect のシム）を使った。git だけ
        case commandLineToolsShim
    }

    /// 見つけたパス。シンボリックリンクは解決しない
    public var url: URL
    public var source: Source
    /// `--version` の出力の最初の空でない行。取れなければ nil
    public var version: String?
    /// 見つけた時刻
    public var locatedAt: Date
}

/// 実行ファイルを探し、版を取る（設計書 4.3）。
///
/// 手動指定 → 解決済みの PATH の順に探す。git は最後に `/usr/bin/git` を使う。`/usr/bin/git` は xcselect の
/// シムなので、`xcode-select -p` で開発者ツールの場所を確かめられたときだけ使い、確かめる前には実行しない
/// （未導入のときにインストールのダイアログを出さないため）。結果はキャッシュしない。
public struct ExecutableLocator: Sendable {
    /// 探し方。テストでは偽の `xcode-select` やシムを注入する
    public struct Configuration: Sendable {
        /// `--version` のタイムアウト
        public var versionTimeout: Duration = .seconds(5)
        /// 版を取るときと `xcode-select` の作業ディレクトリ
        public var workingDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        /// git のシム
        public var gitShim = URL(filePath: "/usr/bin/git")
        /// 開発者ツールの場所を確かめる `xcode-select`
        public var xcodeSelect = URL(filePath: "/usr/bin/xcode-select")
        /// `xcode-select -p` のタイムアウト
        public var xcodeSelectTimeout: Duration = .seconds(5)

        public init() {}
    }

    public let configuration: Configuration
    private let runner: any ProcessRunning

    /// 版の取得と `xcode-select` の出力の上限
    static let outputLimits = OutputLimits(standardOutput: 64 * 1024, standardError: 64 * 1024)

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit",
        category: "ProcessKit.locate"
    )

    public init(configuration: Configuration = Configuration(), runner: any ProcessRunning = ProcessRunner()) {
        self.configuration = configuration
        self.runner = runner
    }

    /// 実行ファイルを探し、版を取る。
    ///
    /// - 手動指定（`override`）があれば、PATH より優先する。絶対パスでない、ない、実行できないときは、PATH に
    ///   戻らずに `ProcessError.executableNotFound` か `.executableNotRunnable` を投げる。
    /// - なければ `environment` の PATH を前から探す。`name` に `/` を含むときは探さない。
    /// - git は、PATH になければ最後に `Configuration.gitShim` を使う。
    /// - 版の取得に失敗しても、探索は失敗にしない（`version` が nil）。
    ///
    /// - Returns: 見つからなければ nil
    /// - Throws: 手動指定の誤り（`ProcessError`）と `CancellationError`
    public func locate(name: String, override: URL?, environment: ProcessEnvironment) async throws -> LocatedExecutable? {
        try Task.checkCancellation()

        if let override {
            guard override.isFileURL, override.path(percentEncoded: false).hasPrefix("/") else {
                throw ProcessError.executableNotFound(override)
            }
            switch Self.fileStatus(override) {
            case .missing:
                throw ProcessError.executableNotFound(override)
            case .notExecutable:
                throw ProcessError.executableNotRunnable(override)
            case .executable:
                break
            }
            if isGitShim(override), try await !commandLineToolsAvailable(environment: environment) {
                throw ProcessError.executableNotRunnable(override)
            }
            return try await located(override, source: .override, name: name, environment: environment)
        }

        guard !name.isEmpty, !name.contains("/") else { return nil }

        // シムを確かめた結果。PATH に同じシムが何度出ても、確かめるのは 1 回だけにする
        var isShimUsable: Bool?
        for directory in Self.searchPath(of: environment) {
            let candidate = URL(filePath: directory, directoryHint: .isDirectory)
                .appending(path: name, directoryHint: .notDirectory)
            guard Self.fileStatus(candidate) == .executable else { continue }
            if isGitShim(candidate) {
                if isShimUsable == nil {
                    isShimUsable = try await commandLineToolsAvailable(environment: environment)
                }
                guard isShimUsable == true else { continue }
            }
            return try await located(candidate, source: .searchPath, name: name, environment: environment)
        }

        if name == "git", Self.fileStatus(configuration.gitShim) == .executable {
            let usable = if let isShimUsable { isShimUsable } else {
                try await commandLineToolsAvailable(environment: environment)
            }
            if usable {
                return try await located(
                    configuration.gitShim,
                    source: .commandLineToolsShim,
                    name: name,
                    environment: environment
                )
            }
        }
        Self.logger.info("Executable \(name, privacy: .public) was not found")
        return nil
    }

    /// `executable --version` の出力の最初の空でない行。標準出力が空なら標準エラーから取る。
    /// 0 以外の終了、タイムアウト、起動の失敗、出力なしのときは nil。投げるのは `CancellationError` だけ
    public func version(of executable: URL, environment: ProcessEnvironment) async throws -> String? {
        let spec = CommandSpec(
            executable: executable,
            arguments: ["--version"],
            environment: environment,
            workingDirectory: configuration.workingDirectory
        )
        let result: CommandResult
        do {
            result = try await runner.run(spec, limits: Self.outputLimits, timeout: configuration.versionTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let description = (error as? ProcessError)?.logDescription ?? "unknown error"
            Self.logger.error("Could not get the version: \(description, privacy: .public)")
            return nil
        }
        guard result.isSuccess else {
            Self.logger.error("Getting the version finished with \(String(describing: result.status), privacy: .public)")
            return nil
        }
        return Self.firstLine(of: result.standardOutput) ?? Self.firstLine(of: result.standardError)
    }

    // MARK: - 内部

    private func located(
        _ url: URL,
        source: LocatedExecutable.Source,
        name: String,
        environment: ProcessEnvironment
    ) async throws -> LocatedExecutable {
        let version = try await version(of: url, environment: environment)
        Self.logger.info(
            "Located \(name, privacy: .public) (\(String(describing: source), privacy: .public)) at \(url.path(percentEncoded: false), privacy: .private), version \(version != nil ? "known" : "unknown", privacy: .public)"
        )
        return LocatedExecutable(url: url, source: source, version: version, locatedAt: Date())
    }

    private func isGitShim(_ url: URL) -> Bool {
        url.standardizedFileURL.path(percentEncoded: false)
            == configuration.gitShim.standardizedFileURL.path(percentEncoded: false)
    }

    /// `xcode-select -p` が 0 で終わり、出力したディレクトリが存在するか
    private func commandLineToolsAvailable(environment: ProcessEnvironment) async throws -> Bool {
        let spec = CommandSpec(
            executable: configuration.xcodeSelect,
            arguments: ["-p"],
            environment: environment,
            workingDirectory: configuration.workingDirectory
        )
        let result: CommandResult
        do {
            result = try await runner.run(spec, limits: Self.outputLimits, timeout: configuration.xcodeSelectTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let description = (error as? ProcessError)?.logDescription ?? "unknown error"
            Self.logger.error("xcode-select failed: \(description, privacy: .public)")
            return false
        }
        guard result.isSuccess, let path = Self.firstLine(of: result.standardOutput), path.hasPrefix("/") else {
            Self.logger.notice("The developer tools are not available; the git shim is not used")
            return false
        }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        if !exists {
            Self.logger.notice("The developer directory does not exist; the git shim is not used")
        }
        return exists
    }

    /// PATH の項目。空の項目と相対パスの項目を除く
    static func searchPath(of environment: ProcessEnvironment) -> [String] {
        (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
    }

    enum FileStatus {
        case missing
        /// ディレクトリ、または実行権限がない
        case notExecutable
        case executable
    }

    static func fileStatus(_ url: URL) -> FileStatus {
        let path = url.path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return .missing }
        guard !isDirectory.boolValue, access(path, X_OK) == 0 else { return .notExecutable }
        return .executable
    }

    /// 最初の空でない行（前後の空白を除く）
    static func firstLine(of data: Data) -> String? {
        String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }
}
