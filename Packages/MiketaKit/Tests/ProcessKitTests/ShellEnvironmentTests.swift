import Darwin
import Foundation
@testable import ProcessKit
import System
import Testing

/// シェル環境の取得（設計書 4.2）。
///
/// ユーザーの実際のログインシェルと rc は実行しない。一時ディレクトリに置いた偽のシェルと偽の `path_helper` を
/// `Configuration` で注入する。
struct ShellEnvironmentTests {
    // MARK: 取得

    @Test func resolvesFromLoginShell() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory)
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .loginShell(shell))
            #expect(resolved.environment["FROM_RC"] == "yes")
            #expect(resolved.environment["PATH"] == testEnvironment["PATH"])
            #expect(resolved.duration > .zero)
        }
    }

    @Test func nonzeroExitStatusStillGivesTheResult() async throws {
        try await withTemporaryDirectory { directory in
            // rc の誤りで、シェルが 0 以外で終わる
            let shell = try makeFakeShell(named: "zsh", in: directory)
            let configuration = try fakeShellConfiguration(
                shell: shell,
                directory: directory,
                environment: ["FAKE_SHELL_STATUS": "1"]
            )

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .loginShell(shell))
            #expect(resolved.environment["FROM_RC"] == "yes")
        }
    }

    @Test func noiseOnStandardOutputAndErrorIsNotMixedIn() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "bash", in: directory)
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .loginShell(shell))
            #expect(resolved.environment["NOISE_FROM_STDOUT"] == nil)
            #expect(resolved.environment["NOISE_WITH_NUL"] == nil)
            #expect(resolved.environment["NOISE_AFTER_COMMAND"] == nil)
            #expect(!resolved.environment.variables.keys.contains { $0.contains("noise") })
        }
    }

    @Test func removesShellOwnedAndIdentifyingVariables() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory)
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .loginShell(shell))
            for name in ["SHLVL", "PWD", "_", "MIKETA_RESOLVING_SHELL_ENVIRONMENT", "DISABLE_AUTO_UPDATE"] {
                #expect(resolved.environment[name] == nil, "\(name) should be removed")
            }
            // シェルには渡している
            #expect(resolved.environment["SEEN_DISABLE_AUTO_UPDATE"] == "true")
            #expect(resolved.environment["SEEN_IDENTIFIER"] == "1")
        }
    }

    @Test func keepsDisableAutoUpdateThatTheAppAlreadyHad() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory)
            let configuration = try fakeShellConfiguration(
                shell: shell,
                directory: directory,
                environment: ["DISABLE_AUTO_UPDATE": "true"]
            )

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.environment["DISABLE_AUTO_UPDATE"] == "true")
        }
    }

    @Test func doesNotInheritTheTestProcessEnvironment() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory)
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            // 環境は baseEnvironment から作る（HOME は testEnvironment にない）
            #expect(resolved.environment["HOME"] == nil)
        }
    }

    // MARK: シェルごとの引数

    @Test(arguments: [
        ("zsh", ["-l", "-i", "-c", "/usr/bin/env -0 >/dev/fd/63"]),
        ("bash", ["-l", "-i", "-c", "/usr/bin/env -0 >/dev/fd/63"]),
        ("fish", ["-l", "-c", "/usr/bin/env -0 >/dev/fd/63"]),
        ("nu", ["-l", "-e", "^/bin/sh -c '/usr/bin/env -0 >/dev/fd/63'; exit"]),
    ])
    func argumentsForEachShell(name: String, expected: [String]) async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: name, in: directory)
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(try recordedArguments(in: directory) == expected)
            #expect(resolved.source == .loginShell(shell))
            #expect(resolved.environment["FROM_RC"] == "yes")
        }
    }

    @Test(arguments: ["csh", "tcsh"])
    func cshReceivesTheResultBetweenMarkersOnStandardOutput(name: String) async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: name, in: directory)
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            let arguments = try recordedArguments(in: directory)
            #expect(arguments.prefix(2) == ["-i", "-c"])
            #expect(arguments.count == 3)
            let command = try #require(arguments.last)
            #expect(command.hasPrefix("/usr/bin/printf %s MIKETA-SHELL-ENVIRONMENT-"))
            #expect(command.contains("; /usr/bin/env -0; "))
            #expect(!command.contains("/dev/fd/"))
            #expect(resolved.source == .loginShell(shell))
            #expect(resolved.environment["FROM_RC"] == "yes")
            // 印の外の雑音は混ざらない
            #expect(resolved.environment["NOISE_FROM_STDOUT"] == nil)
            #expect(resolved.environment["NOISE_WITH_NUL"] == nil)
            #expect(resolved.environment["NOISE_AFTER_COMMAND"] == nil)
            #expect(resolved.environment["SHLVL"] == nil)
        }
    }

    @Test func shellKindIsDecidedByTheExecutableName() {
        #expect(ShellKind(shell: URL(filePath: "/bin/zsh")) == .posix)
        #expect(ShellKind(shell: URL(filePath: "/opt/homebrew/bin/fish")) == .fish)
        #expect(ShellKind(shell: URL(filePath: "/usr/local/bin/nu")) == .nu)
        #expect(ShellKind(shell: URL(filePath: "/bin/csh")) == .csh)
        #expect(ShellKind(shell: URL(filePath: "/bin/tcsh")) == .csh)
        #expect(ShellKind(shell: URL(filePath: "/bin/-zsh")) == .posix)
        #expect(ShellKind(shell: URL(filePath: "/somewhere/-fish")) == .fish)
        #expect(ShellKind(shell: URL(filePath: "/bin/ksh")) == .posix)
    }

    // MARK: 失敗と退避

    @Test func timeoutTerminatesTheProcessGroupAndFallsBack() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            // rc が止まる。子と孫もグループに残る
            let shell = try makeFakeShell(
                named: "zsh",
                in: directory,
                beforeCommand: """
                    echo $$ >> "$PIDFILE"
                    sleep 60 & echo $! >> "$PIDFILE"
                    sh -c 'trap "" TERM; sleep 60 & echo $! >> "$PIDFILE"; wait' & echo $! >> "$PIDFILE"
                    wait
                    """
            )
            var configuration = try fakeShellConfiguration(
                shell: shell,
                directory: directory,
                environment: ["PIDFILE": pidFile.path]
            )
            // 負荷が高いときでも、タイムアウトの前に 4 つの pid が書かれるよう長めにする
            configuration.timeout = .seconds(2)

            let start = ContinuousClock.now
            let resolved = await ShellEnvironment.resolve(configuration)
            let elapsed = ContinuousClock.now - start

            #expect(resolved.source == .fallback(.timedOut(.seconds(2))))
            #expect(resolved.environment["FROM_RC"] == nil)
            #expect(resolved.environment["PATH"]?.hasPrefix("/helper/a:/helper/b") == true)
            #expect(elapsed < .seconds(20))
            try await expectAllGone(pidFile.pids())
            #expect(pidFile.pids().count == 4)
        }
    }

    /// rc が常駐プロセスを起動し、それが標準出力と標準エラーを持ち続けても、シェルが終われば戻る。
    /// 常駐プロセスは終了させず、シェルが終わった後に出力しても止まらない（ターミナルでログインしたときと同じ。
    /// 設計書 4.2）
    @Test(arguments: ["zsh", "bash", "fish", "nu"])
    func backgroundProcessHoldingTheOutputIsLeftRunning(name: String) async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let marker = directory.appending(path: "survived")
            // 出力を向け直さずに常駐する子。標準出力と標準エラーを引き継いだまま残り、シェルが終わった後に書く。
            // 最後は exec で sleep に置き換わるので、書いた pid で終了させられる
            let shell = try makeFakeShell(
                named: name,
                in: directory,
                beforeCommand: """
                    (sleep 1; echo late; echo late >&2; echo survived > "$MARKER"; exec sleep 30) &
                    echo $! >> "$PIDFILE"
                    """
            )
            let configuration = try fakeShellConfiguration(
                shell: shell,
                directory: directory,
                environment: ["PIDFILE": pidFile.path, "MARKER": marker.path(percentEncoded: false)]
            )

            let start = ContinuousClock.now
            let resolved = await ShellEnvironment.resolve(configuration)
            let elapsed = ContinuousClock.now - start

            #expect(resolved.source == .loginShell(shell))
            #expect(resolved.environment["FROM_RC"] == "yes")
            #expect(elapsed < .seconds(2), "took \(elapsed)")
            let pids = pidFile.pids()
            #expect(pids.count == 1)
            // シェルが終わった後に標準出力と標準エラーへ書いても、SIGPIPE などで止まらない
            try await eventually(timeout: .seconds(10)) {
                FileManager.default.fileExists(atPath: marker.path(percentEncoded: false))
            }
            #expect(pids.allSatisfy(isAlive), "the background process should be left running")
        }
    }

    @Test func shellThatGivesNoResultFallsBack() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory, beforeCommand: "exit 3")
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .fallback(.noResult(.exited(3))))
        }
    }

    @Test func missingShellFallsBack() async throws {
        try await withTemporaryDirectory { directory in
            let shell = directory.appending(path: "no-such-shell")
            let configuration = try fakeShellConfiguration(shell: shell, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .fallback(.launchFailed(.executableNotFound(shell))))
        }
    }

    @Test func noShellFallsBack() async throws {
        try await withTemporaryDirectory { directory in
            let configuration = try fakeShellConfiguration(shell: nil, directory: directory)

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.source == .fallback(.shellNotFound))
        }
    }

    @Test func fallbackOrderIsPathHelperThenExistingKnownDirectories() async throws {
        try await withTemporaryDirectory { directory in
            let known1 = directory.appending(path: "known1", directoryHint: .isDirectory)
            let known2 = directory.appending(path: "known2", directoryHint: .isDirectory)
            let missing = directory.appending(path: "missing", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: known1, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: known2, withIntermediateDirectories: true)
            var configuration = try fakeShellConfiguration(
                shell: nil,
                directory: directory,
                environment: ["SHLVL": "2", "PWD": "/app", "_": "/app/binary", "KEPT": "yes"],
                knownDirectories: [known2, missing, known1]
            )
            // path_helper の PATH に known1 が入っているとき、重複は前を残す
            configuration.pathHelper = try makeFakePathHelper(
                path: "/helper/a:\(pathString(known1))",
                in: directory.appending(path: "helper2", directoryHint: .isDirectory)
            )

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.environment["PATH"] == "/helper/a:\(pathString(known1)):\(pathString(known2))")
            #expect(resolved.environment["KEPT"] == "yes")
            #expect(resolved.environment["SHLVL"] == nil)
            #expect(resolved.environment["PWD"] == nil)
            #expect(resolved.environment["_"] == nil)
        }
    }

    @Test func fallbackUsesTheAppPathWhenPathHelperFails() async throws {
        try await withTemporaryDirectory { directory in
            let known = directory.appending(path: "known", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: known, withIntermediateDirectories: true)
            var configuration = try fakeShellConfiguration(shell: nil, directory: directory, knownDirectories: [known])
            configuration.pathHelper = try writeExecutable(
                "#!/bin/sh\nexit 1\n",
                named: "failing_path_helper",
                in: directory
            )

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin:\(pathString(known))")
        }
    }

    @Test func fallbackUsesTheAppPathWhenPathHelperIsMissing() async throws {
        try await withTemporaryDirectory { directory in
            var configuration = try fakeShellConfiguration(shell: nil, directory: directory)
            configuration.pathHelper = directory.appending(path: "no-such-path-helper")

            let resolved = await ShellEnvironment.resolve(configuration)

            #expect(resolved.environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        }
    }

    // MARK: シェルの選び方

    @Test func loginShellPrefersPasswd() {
        typealias Configuration = ShellEnvironment.Configuration
        #expect(Configuration.loginShell(passwd: "/bin/zsh", environment: "/bin/bash") == URL(filePath: "/bin/zsh"))
        #expect(Configuration.loginShell(passwd: nil, environment: "/bin/bash") == URL(filePath: "/bin/bash"))
        #expect(Configuration.loginShell(passwd: "", environment: "/bin/bash") == URL(filePath: "/bin/bash"))
        #expect(Configuration.loginShell(passwd: "zsh", environment: "/bin/bash") == URL(filePath: "/bin/bash"))
        #expect(Configuration.loginShell(passwd: nil, environment: "bash") == nil)
        #expect(Configuration.loginShell(passwd: nil, environment: nil) == nil)
    }

    // MARK: 結果の読み方

    @Test func parsesNulSeparatedVariables() {
        let bytes = Array("A=1\0B=x=y\0=nameless\0NO_EQUALS\0EMPTY=\0MULTI=line1\nline2\0".utf8)
        #expect(ShellEnvironment.parse(bytes) == ["A": "1", "B": "x=y", "EMPTY": "", "MULTI": "line1\nline2"])
        #expect(ShellEnvironment.parse([]) == [:])
    }

    @Test func extractsBetweenMarkers() {
        let marker = Array("MARK".utf8)
        #expect(ShellEnvironment.extract(between: marker, in: Array("noiseMARKA=1\0MARKnoise".utf8)) == Array("A=1\0".utf8))
        #expect(ShellEnvironment.extract(between: marker, in: Array("noiseMARKA=1".utf8)) == nil)
        #expect(ShellEnvironment.extract(between: marker, in: Array("MARKMARK".utf8)) == [])
        #expect(ShellEnvironment.extract(between: marker, in: []) == nil)
    }
}

/// キャッシュ、待ち方、再取得（設計書 4.2 の API）。
struct ShellEnvironmentCachingTests {
    @Test func resolvedIsCachedAndRefreshResolvesAgain() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory)
            let environment = ShellEnvironment(configuration: try fakeShellConfiguration(shell: shell, directory: directory))
            #expect(environment.latest == nil)

            let first = try await environment.resolved()
            let second = try await environment.resolved()
            #expect(first.source == .loginShell(shell))
            #expect(first.resolvedAt == second.resolvedAt)
            #expect(recordedRuns(in: directory) == 1)
            #expect(environment.latest?.resolvedAt == first.resolvedAt)

            let refreshed = try await environment.refresh()
            #expect(refreshed.resolvedAt > first.resolvedAt)
            #expect(recordedRuns(in: directory) == 2)
            #expect(environment.latest?.resolvedAt == refreshed.resolvedAt)
        }
    }

    @Test func concurrentWaitersShareOneResolution() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory, beforeCommand: "sleep 0.3")
            let environment = ShellEnvironment(configuration: try fakeShellConfiguration(shell: shell, directory: directory))

            let results = try await withThrowingTaskGroup(of: ResolvedShellEnvironment.self) { group in
                for _ in 0..<5 {
                    group.addTask { try await environment.resolved() }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }

            #expect(results.count == 5)
            #expect(Set(results.map(\.resolvedAt)).count == 1)
            #expect(recordedRuns(in: directory) == 1)
        }
    }

    @Test func startBeginsWithoutWaiting() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory, beforeCommand: "sleep 0.3")
            let environment = ShellEnvironment(configuration: try fakeShellConfiguration(shell: shell, directory: directory))

            let start = ContinuousClock.now
            environment.start()
            environment.start()
            #expect(ContinuousClock.now - start < .milliseconds(200))

            try await eventually { environment.latest != nil }
            #expect(environment.latest?.source == .loginShell(shell))
            _ = try await environment.resolved()
            #expect(recordedRuns(in: directory) == 1)
        }
    }

    @Test func cancellingAWaiterDoesNotStopTheResolution() async throws {
        try await withTemporaryDirectory { directory in
            let shell = try makeFakeShell(named: "zsh", in: directory, beforeCommand: "sleep 1")
            let environment = ShellEnvironment(configuration: try fakeShellConfiguration(shell: shell, directory: directory))

            let waiter = Task { try await environment.resolved() }
            try await Task.sleep(for: .milliseconds(100))
            let cancelledAt = ContinuousClock.now
            waiter.cancel()
            await #expect(throws: CancellationError.self) {
                try await waiter.value
            }
            #expect(ContinuousClock.now - cancelledAt < .milliseconds(800))

            let resolved = try await environment.resolved()
            #expect(resolved.source == .loginShell(shell))
            #expect(recordedRuns(in: directory) == 1)
        }
    }

    @Test func alreadyCancelledWaiterThrows() async throws {
        let environment = ShellEnvironment(fixed: testEnvironment)
        let waiter = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await environment.resolved()
        }
        await #expect(throws: CancellationError.self) {
            try await waiter.value
        }
    }

    @Test func fixedEnvironmentNeverRunsAShell() async throws {
        let environment = ShellEnvironment(fixed: ProcessEnvironment(["PATH": "/fixed/bin"]))
        environment.start()

        #expect(environment.latest?.source == .fixed)
        let resolved = try await environment.resolved()
        #expect(resolved.environment["PATH"] == "/fixed/bin")
        #expect(resolved.source == .fixed)
        let refreshed = try await environment.refresh()
        #expect(refreshed.resolvedAt == resolved.resolvedAt)
    }
}

/// 標準の 3 つのほかに記述子を子プロセスへ渡す（設計書 4.2 の「記述子の渡し方」）。
struct ProcessRunnerDescriptorPassingTests {
    let runner = ProcessRunner(terminationGracePeriod: .milliseconds(500))

    /// 名前を消した一時ファイルを、番号 `number` に複製して開く
    func temporaryFile(at number: CInt) throws -> FileDescriptor {
        let file = try UnlinkedTemporaryFile.open(prefix: "ProcessKitTests")
        defer { try? file.close() }
        let duplicate = fcntl(file.rawValue, F_DUPFD_CLOEXEC, number)
        try #require(duplicate >= number)
        return FileDescriptor(rawValue: duplicate)
    }

    @Test func passesADescriptorUnderAnotherNumber() async throws {
        let file = try temporaryFile(at: 40)
        defer { try? file.close() }

        let result = try await runner.run(
            shell("echo noise; printf 'A=1\\0' >&3"),
            limits: .standard,
            timeout: .seconds(60),
            passing: [3: file]
        )

        #expect(result.standardOutputText == "noise\n")
        #expect(try UnlinkedTemporaryFile.readAll(file, limit: 1024) == Array("A=1\0".utf8))
    }

    @Test func passesADescriptorUnderTheSameNumber() async throws {
        // 元と先の番号が同じときは addinherit_np で渡す
        let file = try temporaryFile(at: 40)
        defer { try? file.close() }
        let number = file.rawValue

        let result = try await runner.run(
            shell("printf ok >&\(number)"),
            limits: .standard,
            timeout: .seconds(60),
            passing: [number: file]
        )

        #expect(result.isSuccess)
        #expect(try UnlinkedTemporaryFile.readAll(file, limit: 1024) == Array("ok".utf8))
    }

    @Test func otherDescriptorsAreNotPassed() async throws {
        let file = try temporaryFile(at: 40)
        defer { try? file.close() }

        let result = try await runner.run(
            shell("printf x >/dev/fd/40"),
            limits: .standard,
            timeout: .seconds(60)
        )

        #expect(!result.isSuccess)
    }

    @Test func readAllStopsAtTheLimit() throws {
        let file = try UnlinkedTemporaryFile.open(prefix: "ProcessKitTests")
        defer { try? file.close() }
        _ = try file.writeAll(Array(repeating: UInt8(ascii: "x"), count: 100))

        #expect(try UnlinkedTemporaryFile.readAll(file, limit: 100)?.count == 100)
        #expect(try UnlinkedTemporaryFile.readAll(file, limit: 99) == nil)
    }
}
