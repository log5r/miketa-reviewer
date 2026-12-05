import Darwin
import Foundation
import os
import Synchronization
import System

/// ログインシェルから取得した、子プロセスの環境の基（設計書 4.2）。アプリ全体で 1 つ持つ。
///
/// GUI アプリの環境には、ユーザーがシェルで設定した PATH などがない。そこでログインシェルを 1 回実行して
/// 環境を取得し、メモリにだけ持つ。子プロセスを起動する部品は、起動のたびに `resolved()` を await して
/// その環境を基に `CommandSpec` を作る。取得に失敗したときは、退避した環境を返す。
///
/// 状態は `Mutex` で守る。取得の本体は `@concurrent` の関数で、メインアクターの外で動く。
public final class ShellEnvironment: Sendable {
    /// 取得のしかた。テストでは偽のシェルなどを注入する
    public struct Configuration: Sendable {
        /// ログインシェル。nil なら実行せずに退避する（`ShellEnvironmentError.shellNotFound`）
        public var shell: URL?
        /// シェルに渡す環境の基。実際にはアプリの環境（`ProcessInfo`）
        public var baseEnvironment: ProcessEnvironment
        /// シェルの作業ディレクトリ。実際にはホーム
        public var workingDirectory: URL
        /// シェルのタイムアウト。超えたらプロセスグループごと終了して退避する
        public var timeout: Duration = .seconds(10)
        /// TERM を送ってから KILL を送るまでの猶予
        public var terminationGracePeriod: Duration = .seconds(2)
        /// 退避で PATH を得る `path_helper`
        public var pathHelper = URL(filePath: "/usr/libexec/path_helper")
        /// `path_helper` のタイムアウト
        public var pathHelperTimeout: Duration = .seconds(5)
        /// 退避で PATH の後ろに足すディレクトリ。存在するものだけを足す
        public var knownDirectories: [URL]

        public init(shell: URL?, baseEnvironment: ProcessEnvironment, workingDirectory: URL, knownDirectories: [URL]) {
            self.shell = shell
            self.baseEnvironment = baseEnvironment
            self.workingDirectory = workingDirectory
            self.knownDirectories = knownDirectories
        }

        /// 実際の値。シェルは passwd を優先して `$SHELL` を使い、環境はアプリの環境、作業ディレクトリはホーム
        public static func current() -> Configuration {
            let environment = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser
            return Configuration(
                shell: loginShell(passwd: passwdShell(), environment: environment["SHELL"]),
                baseEnvironment: ProcessEnvironment(environment),
                workingDirectory: home,
                knownDirectories: [
                    home.appending(path: ".local/bin", directoryHint: .isDirectory),
                    URL(filePath: "/opt/homebrew/bin", directoryHint: .isDirectory),
                    URL(filePath: "/usr/local/bin", directoryHint: .isDirectory),
                ]
            )
        }

        /// ログインシェルを選ぶ。passwd の値を優先し、なければ `$SHELL` を使う。絶対パスでない値は使わない
        public static func loginShell(passwd: String?, environment: String?) -> URL? {
            for candidate in [passwd, environment] {
                if let candidate, candidate.hasPrefix("/") {
                    return URL(filePath: candidate, directoryHint: .notDirectory)
                }
            }
            return nil
        }

        /// passwd のログインシェル。`getpwuid` はスレッド安全でないので `getpwuid_r` を使う
        private static func passwdShell() -> String? {
            var entry = passwd()
            var result: UnsafeMutablePointer<passwd>?
            var buffer = [CChar](repeating: 0, count: 4096)
            let status = getpwuid_r(getuid(), &entry, &buffer, buffer.count, &result)
            guard status == 0, result != nil, let shell = entry.pw_shell else { return nil }
            return String(cString: shell)
        }
    }

    /// nil なら `init(fixed:)` で作った
    private let configuration: Configuration?
    private let state: Mutex<State>

    private struct State {
        var latest: ResolvedShellEnvironment?
        var isResolving = false
        var waiters: [UInt64: CheckedContinuation<ResolvedShellEnvironment, any Error>] = [:]
        var nextWaiterID: UInt64 = 0
    }

    /// `configuration` で取得する。取得は `start()`、`resolved()`、`refresh()` のどれかを呼ぶまで始めない
    public init(configuration: Configuration) {
        self.configuration = configuration
        state = Mutex(State())
    }

    /// 解決済みの状態で始める。シェルを実行せず、`refresh()` でも取得しない（テスト、UI テストで起動したアプリ）
    public init(fixed environment: ProcessEnvironment) {
        configuration = nil
        state = Mutex(State(latest: ResolvedShellEnvironment(
            environment: environment,
            source: .fixed,
            resolvedAt: Date(),
            duration: .zero
        )))
    }

    /// 取得を始める。待たずに戻る。取得中か取得済みなら何もしない
    public func start() {
        let startsResolution = state.withLock { state in
            guard state.latest == nil, !state.isResolving, configuration != nil else { return false }
            state.isResolving = true
            return true
        }
        if startsResolution {
            launchResolution()
        }
    }

    /// 解決済みの環境。取得済みならそれを、取得中なら終わるのを待って返す。まだ始めていなければ始める。
    ///
    /// 投げるのは `CancellationError` だけで、待っている Task がキャンセルされたときに投げる。
    /// 取得そのものは止めない。取得の失敗は投げずに、退避した環境（`Source.fallback`）を返す。
    public func resolved() async throws -> ResolvedShellEnvironment {
        try await waitForResult(refreshing: false)
    }

    /// 取得し直す（SET-06）。取得中なら、その結果を待って返す。`init(fixed:)` で作ったときは取得せずに返す。
    /// 投げるのは `resolved()` と同じく `CancellationError` だけ
    public func refresh() async throws -> ResolvedShellEnvironment {
        try await waitForResult(refreshing: true)
    }

    /// 最後に取得した結果。待たない（設定画面の表示）。まだ一度も取得していなければ nil
    public var latest: ResolvedShellEnvironment? {
        state.withLock { $0.latest }
    }

    // MARK: - 待つ側

    private enum WaitAction {
        case resume(ResolvedShellEnvironment)
        case cancel
        case wait(startsResolution: Bool)
    }

    private func waitForResult(refreshing: Bool) async throws -> ResolvedShellEnvironment {
        let id = state.withLock { state in
            state.nextWaiterID += 1
            return state.nextWaiterID
        }
        let canResolve = configuration != nil
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let action = state.withLock { state -> WaitAction in
                    // キャンセルの印は、onCancel より前に立つ。ロックの中で確かめれば、onCancel との間で
                    // 待ち手を取りこぼさない
                    if Task.isCancelled {
                        return .cancel
                    }
                    if !state.isResolving, let latest = state.latest, !refreshing || !canResolve {
                        return .resume(latest)
                    }
                    state.waiters[id] = continuation
                    if state.isResolving {
                        return .wait(startsResolution: false)
                    }
                    state.isResolving = true
                    return .wait(startsResolution: true)
                }
                switch action {
                case .resume(let result):
                    continuation.resume(returning: result)
                case .cancel:
                    continuation.resume(throwing: CancellationError())
                case .wait(let startsResolution):
                    if startsResolution {
                        launchResolution()
                    }
                }
            }
        } onCancel: {
            let continuation = state.withLock { $0.waiters.removeValue(forKey: id) }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// 取得の Task を始める。呼ぶ前に `isResolving` を立てておく
    private func launchResolution() {
        guard let configuration else { return }
        Task {
            let result = await Self.resolve(configuration)
            let waiters = state.withLock { state in
                state.latest = result
                state.isResolving = false
                let waiters = state.waiters
                state.waiters = [:]
                return waiters
            }
            for continuation in waiters.values {
                continuation.resume(returning: result)
            }
        }
    }
}

/// 解決済みのシェル環境（設計書 4.2）。
public struct ResolvedShellEnvironment: Sendable {
    /// どこから得たか
    public enum Source: Sendable, Hashable {
        /// ログインシェルから取得した
        case loginShell(URL)
        /// 取得に失敗して退避した。値は失敗の理由（設定画面に出す）
        case fallback(ShellEnvironmentError)
        /// `ShellEnvironment(fixed:)` で与えた
        case fixed
    }

    /// 子プロセスの環境の基（`CommandSpec.environment`）
    public var environment: ProcessEnvironment
    public var source: Source
    /// 取得し終えた時刻
    public var resolvedAt: Date
    /// 取得にかかった時間（退避を含む）
    public var duration: Duration
}

/// ログインシェルから環境を取得できなかった理由（設計書 4.2）。
public enum ShellEnvironmentError: Error, Sendable, Hashable {
    /// passwd にも `$SHELL` にも、絶対パスのシェルがない
    case shellNotFound
    /// シェルを起動できない、または入出力に失敗した
    case launchFailed(ProcessError)
    /// タイムアウトを過ぎたので、プロセスグループを終了した。値は指定したタイムアウト
    case timedOut(Duration)
    /// シェルは終わったが、結果を 1 つも取り出せなかった。値はシェルの終わり方
    case noResult(TerminationStatus)
}

// MARK: - 取得の本体

extension ShellEnvironment {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit",
        category: "ProcessKit.environment"
    )

    /// シェルに足す識別用の変数。rc から取得中であることを判別できる。結果からは除く
    static let identifierVariable = "MIKETA_RESOLVING_SHELL_ENVIRONMENT"
    /// 結果から除く変数（シェル自身が設定する値）
    static let shellOwnedVariables: Set<String> = ["SHLVL", "PWD", "_"]
    /// 結果を受ける記述子の番号。macOS の bash は対話的なログインシェルで 3〜19 番に close-on-exec を付けるので、
    /// 20 番以上にする（設計書 4.2）
    static let resultDescriptor: CInt = 63
    /// csh の標準出力（結果を含む）の上限と標準エラーの末尾。ほかのシェルでは出力を読まない
    static let outputLimits = OutputLimits(standardOutput: 16 * 1024 * 1024, standardError: 64 * 1024)
    /// 記述子で受ける結果の上限
    static let resultLimit = 16 * 1024 * 1024

    /// 取得する。失敗したら退避した環境を返す。メインアクターの外で動く
    @concurrent
    static func resolve(_ configuration: Configuration) async -> ResolvedShellEnvironment {
        let start = ContinuousClock.now
        let reason: ShellEnvironmentError
        do throws(ShellEnvironmentError) {
            guard let shell = configuration.shell else { throw .shellNotFound }
            let environment = try await loginShellEnvironment(shell: shell, configuration: configuration)
            return ResolvedShellEnvironment(
                environment: environment,
                source: .loginShell(shell),
                resolvedAt: Date(),
                duration: ContinuousClock.now - start
            )
        } catch {
            reason = error
        }
        logger.error(
            "Could not resolve the shell environment from the login shell: \(reason.logDescription, privacy: .public)"
        )
        let environment = await fallbackEnvironment(configuration: configuration)
        let duration = ContinuousClock.now - start
        logger.notice(
            "Using the fallback shell environment with \(environment.variables.count, privacy: .public) variables and \(pathEntries(of: environment).count, privacy: .public) PATH entries (resolved in \(duration, privacy: .public))"
        )
        return ResolvedShellEnvironment(
            environment: environment,
            source: .fallback(reason),
            resolvedAt: Date(),
            duration: duration
        )
    }

    /// ログインシェルを実行して環境を取り出す
    static func loginShellEnvironment(
        shell: URL,
        configuration: Configuration
    ) async throws(ShellEnvironmentError) -> ProcessEnvironment {
        let kind = ShellKind(shell: shell)
        let marker = "MIKETA-SHELL-ENVIRONMENT-\(UUID().uuidString)"
        let invocation = kind.invocation(marker: marker)

        var environment = configuration.baseEnvironment
        environment["DISABLE_AUTO_UPDATE"] = "true"
        environment[identifierVariable] = "1"
        let spec = CommandSpec(
            executable: shell,
            arguments: invocation.arguments,
            environment: environment,
            workingDirectory: configuration.workingDirectory
        )

        let start = ContinuousClock.now
        logger.info(
            "Resolving the shell environment with a \(kind.rawValue, privacy: .public) login shell: \(shell.path(percentEncoded: false), privacy: .private)"
        )

        let runner = ProcessRunner(terminationGracePeriod: configuration.terminationGracePeriod)
        let status: TerminationStatus
        var variables: [String: String]
        do {
            switch invocation.channel {
            case .resultDescriptor:
                // 標準出力と標準エラーは /dev/null に向ける。rc が出力を向け直さずに起動した常駐プロセスが、
                // シェルの終了後に書いて SIGPIPE で終わらないようにするため（設計書 4.2）
                let resultFile = try UnlinkedTemporaryFile.open(prefix: "MiketaShellEnvironment")
                defer { try? resultFile.close() }
                status = try await runner.runDiscardingOutput(
                    spec,
                    timeout: configuration.timeout,
                    passing: [resultDescriptor: resultFile]
                )
                variables = try UnlinkedTemporaryFile.readAll(resultFile, limit: resultLimit).map(parse) ?? [:]
                logger.debug("Login shell finished with \(String(describing: status), privacy: .public)")
            case .standardOutput:
                let result = try await runner.run(spec, limits: outputLimits, timeout: configuration.timeout)
                status = result.status
                variables = extract(between: Array(marker.utf8), in: Array(result.standardOutput)).map(parse) ?? [:]
                logger.debug(
                    "Login shell finished with \(String(describing: status), privacy: .public); standard output \(result.standardOutput.count, privacy: .public) bytes, standard error \(result.standardError.count, privacy: .public) bytes"
                )
                if !result.standardError.isEmpty {
                    logger.debug(
                        "Login shell standard error (tail): \(String(decoding: result.standardError, as: UTF8.self), privacy: .private)"
                    )
                }
            }
        } catch let error as ProcessError {
            if case .timedOut(let timeout) = error {
                throw .timedOut(timeout)
            }
            throw .launchFailed(error)
        } catch {
            // 取得の Task はキャンセルしないので、ここには来ない
            throw .launchFailed(.ioFailed(errno: nil))
        }
        let elapsed = ContinuousClock.now - start

        guard !variables.isEmpty else {
            throw .noResult(status)
        }

        for name in shellOwnedVariables {
            variables[name] = nil
        }
        variables[identifierVariable] = nil
        if configuration.baseEnvironment["DISABLE_AUTO_UPDATE"] == nil {
            variables["DISABLE_AUTO_UPDATE"] = nil
        }
        logger.notice(
            "Resolved the shell environment from the \(kind.rawValue, privacy: .public) login shell with \(variables.count, privacy: .public) variables in \(elapsed, privacy: .public) (\(String(describing: status), privacy: .public))"
        )
        return ProcessEnvironment(variables)
    }

    /// 退避の環境。`baseEnvironment` を基に、PATH を「`path_helper -s` の PATH（失敗すれば `baseEnvironment` の
    /// PATH）→ 存在する既知のディレクトリ」の順に並べる。重複は前を残す
    static func fallbackEnvironment(configuration: Configuration) async -> ProcessEnvironment {
        var environment = configuration.baseEnvironment
        environment.removeValues { shellOwnedVariables.contains($0) }

        var entries: [String]
        if let helperEntries = await pathHelperEntries(configuration: configuration) {
            entries = helperEntries
        } else {
            logger.error("path_helper did not give a PATH; using the application's PATH")
            entries = pathEntries(of: configuration.baseEnvironment)
        }
        for directory in configuration.knownDirectories {
            let path = normalizedPath(directory)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                entries.append(path)
            }
        }
        var seen: Set<String> = []
        entries = entries.filter { !$0.isEmpty && seen.insert($0).inserted }
        environment["PATH"] = entries.joined(separator: ":")
        return environment
    }

    /// `path_helper -s` の出力の PATH。失敗したら nil
    static func pathHelperEntries(configuration: Configuration) async -> [String]? {
        let spec = CommandSpec(
            executable: configuration.pathHelper,
            arguments: ["-s"],
            environment: configuration.baseEnvironment,
            workingDirectory: configuration.workingDirectory
        )
        let runner = ProcessRunner(terminationGracePeriod: configuration.terminationGracePeriod)
        guard let result = try? await runner.run(
            spec,
            limits: OutputLimits(standardOutput: 1024 * 1024, standardError: 64 * 1024),
            timeout: configuration.pathHelperTimeout
        ), result.isSuccess else {
            return nil
        }
        // 出力は `PATH="…"; export PATH;` と `MANPATH="…"; export MANPATH;` の行
        let output = String(decoding: result.standardOutput, as: UTF8.self)
        for line in output.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("PATH=\""), let end = line.dropFirst(6).firstIndex(of: "\"") else { continue }
            let value = line[line.index(line.startIndex, offsetBy: 6)..<end]
            let entries = value.split(separator: ":").map(String.init)
            return entries.isEmpty ? nil : entries
        }
        return nil
    }

    /// 環境の PATH の項目
    static func pathEntries(of environment: ProcessEnvironment) -> [String] {
        (environment["PATH"] ?? "").split(separator: ":").map(String.init)
    }

    /// PATH に入れるディレクトリの表記。末尾の `/` を除く
    static func normalizedPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// NUL で区切った `名前=値` を読む。`=` のない項目と名前の空の項目は捨てる
    static func parse(_ bytes: [UInt8]) -> [String: String] {
        var variables: [String: String] = [:]
        for entry in bytes.split(separator: 0, omittingEmptySubsequences: true) {
            guard let equals = entry.firstIndex(of: UInt8(ascii: "=")), equals != entry.startIndex else { continue }
            let name = String(decoding: entry[entry.startIndex..<equals], as: UTF8.self)
            let value = String(decoding: entry[(equals + 1)...], as: UTF8.self)
            variables[name] = value
        }
        return variables
    }

    /// `bytes` のうち、最初の `marker` と次の `marker` に挟まれた部分。なければ nil
    static func extract(between marker: [UInt8], in bytes: [UInt8]) -> [UInt8]? {
        guard !marker.isEmpty, let first = firstRange(of: marker, in: bytes, from: bytes.startIndex),
              let second = firstRange(of: marker, in: bytes, from: first.upperBound) else {
            return nil
        }
        return Array(bytes[first.upperBound..<second.lowerBound])
    }

    private static func firstRange(of marker: [UInt8], in bytes: [UInt8], from start: Int) -> Range<Int>? {
        guard bytes.count >= marker.count, start <= bytes.count - marker.count else { return nil }
        for index in start...(bytes.count - marker.count) where bytes[index..<(index + marker.count)].elementsEqual(marker) {
            return index..<(index + marker.count)
        }
        return nil
    }
}

// MARK: - シェルの種類

/// シェルの種類。実行ファイルの名前で決める（設計書 4.2 の表）
enum ShellKind: String, Sendable {
    /// zsh、bash、sh、ksh など
    case posix
    case fish
    case nu
    /// csh、tcsh
    case csh

    init(shell: URL) {
        var name = shell.lastPathComponent
        // ログインシェルの argv[0] の形（`-zsh`）で渡されても判別できるようにする
        if name.hasPrefix("-") {
            name.removeFirst()
        }
        switch name {
        case "fish": self = .fish
        case "nu": self = .nu
        case "csh", "tcsh": self = .csh
        default: self = .posix
        }
    }

    /// 結果の受け方
    enum Channel: Equatable {
        /// 記述子 `ShellEnvironment.resultDescriptor`
        case resultDescriptor
        /// 標準出力のうち、印に挟まれた部分
        case standardOutput
    }

    struct Invocation: Equatable {
        var arguments: [String]
        var channel: Channel
    }

    /// シェルに渡す引数。`marker` は csh で結果を挟む印（英数字と `-` だけ）
    func invocation(marker: String) -> Invocation {
        // zsh と dash のリダイレクトは 1 桁の番号しか書けないので、`>&63` でなく /dev/fd を使う
        let command = "/usr/bin/env -0 >/dev/fd/\(ShellEnvironment.resultDescriptor)"
        switch self {
        case .posix:
            return Invocation(arguments: ["-l", "-i", "-c", command], channel: .resultDescriptor)
        case .fish:
            return Invocation(arguments: ["-l", "-c", command], channel: .resultDescriptor)
        case .nu:
            // nu の構文で番号を指定して出力を向けられるかを確かめていないので、sh を介す。`-e` は実行の後に対話に入るので抜ける
            return Invocation(arguments: ["-l", "-e", "^/bin/sh -c '\(command)'; exit"], channel: .resultDescriptor)
        case .csh:
            // csh は子プロセスに 3 以上の記述子を渡さないので、標準出力を印で挟む（暫定。設計書 11 章）
            let printMarker = "/usr/bin/printf %s \(marker)"
            return Invocation(
                arguments: ["-i", "-c", "\(printMarker); /usr/bin/env -0; \(printMarker)"],
                channel: .standardOutput
            )
        }
    }
}

// MARK: - ログ

extension ShellEnvironmentError {
    /// ログに出す説明。パスを含めない
    var logDescription: String {
        switch self {
        case .shellNotFound:
            "no login shell"
        case .launchFailed(let error):
            "launch failed (\(error.logDescription))"
        case .timedOut(let timeout):
            "timed out after \(timeout)"
        case .noResult(let status):
            "no result (\(status))"
        }
    }
}

extension ProcessError {
    /// ログに出す説明。パスを含めない（`GitCLI` のログでも使う）
    public var logDescription: String {
        switch self {
        case .executableNotFound: "executable not found"
        case .executableNotRunnable: "executable not runnable"
        case .workingDirectoryUnavailable: "working directory unavailable"
        case .launchFailed(let code): "launch failed, errno \(code.map(String.init) ?? "unknown")"
        case .timedOut(let timeout): "timed out after \(timeout)"
        case .outputLimitExceeded(let limit): "output exceeded \(limit) bytes"
        case .ioFailed(let code): "I/O failed, errno \(code.map(String.init) ?? "unknown")"
        case .lineLengthExceeded(let limit): "a line exceeded \(limit) bytes"
        }
    }
}
