import Foundation
@testable import ProcessKit
import Testing

/// 実行ファイルの探索と版（設計書 4.3）。
///
/// 探す実行ファイル、git のシム、`xcode-select` は、一時ディレクトリに置いた偽物を使う。実際の `/usr/bin/git` は
/// 実行しない。
struct ExecutableLocatorTests {
    /// `--version` で `version` を出すツール。起動されると `$RAN_LOG` に自分のパスを書く
    @discardableResult
    func makeTool(_ name: String, version: String, in directory: URL) throws -> URL {
        try writeExecutable(
            """
            #!/bin/sh
            if [ -n "$RAN_LOG" ]; then echo "$0" >> "$RAN_LOG"; fi
            [ "$1" = "--version" ] && printf '\\n  %s  \\nsecond line\\n' '\(version)'
            """,
            named: name,
            in: directory
        )
    }

    /// `-p` で `path` を出して `status` で終わる偽の `xcode-select`
    func makeXcodeSelect(printing path: String, status: Int32 = 0, in directory: URL) throws -> URL {
        try writeExecutable(
            "#!/bin/sh\necho '\(path)'\nexit \(status)\n",
            named: "xcode-select",
            in: directory.appending(path: "xcode-select-bin", directoryHint: .isDirectory)
        )
    }

    func locator(
        in directory: URL,
        gitShim: URL? = nil,
        xcodeSelect: URL? = nil,
        versionTimeout: Duration = .seconds(5)
    ) -> ExecutableLocator {
        var configuration = ExecutableLocator.Configuration()
        configuration.workingDirectory = directory
        configuration.versionTimeout = versionTimeout
        configuration.gitShim = gitShim ?? directory.appending(path: "no-shim/git")
        configuration.xcodeSelect = xcodeSelect ?? directory.appending(path: "no-xcode-select")
        return ExecutableLocator(configuration: configuration, runner: ProcessRunner(terminationGracePeriod: .milliseconds(500)))
    }

    func environment(path directories: [URL], extra: [String: String] = [:]) -> ProcessEnvironment {
        var environment = ProcessEnvironment(["PATH": directories.map(pathString).joined(separator: ":")])
        for (name, value) in extra {
            environment[name] = value
        }
        return environment
    }

    // MARK: 手動指定と PATH

    @Test func overrideTakesPrecedenceOverPath() async throws {
        try await withTemporaryDirectory { directory in
            let onPath = directory.appending(path: "onpath", directoryHint: .isDirectory)
            let manual = directory.appending(path: "manual", directoryHint: .isDirectory)
            try makeTool("tool", version: "tool 1.0", in: onPath)
            let override = try makeTool("tool", version: "tool 2.0", in: manual)

            let located = try await locator(in: directory)
                .locate(name: "tool", override: override, environment: environment(path: [onPath]))

            #expect(located?.url == override)
            #expect(located?.source == .override)
            #expect(located?.version == "tool 2.0")
        }
    }

    @Test func invalidOverrideThrowsInsteadOfUsingPath() async throws {
        try await withTemporaryDirectory { directory in
            let onPath = directory.appending(path: "onpath", directoryHint: .isDirectory)
            try makeTool("tool", version: "tool 1.0", in: onPath)
            let environment = environment(path: [onPath])
            let locator = locator(in: directory)

            let missing = directory.appending(path: "missing/tool")
            await #expect(throws: ProcessError.executableNotFound(missing)) {
                try await locator.locate(name: "tool", override: missing, environment: environment)
            }

            let notExecutable = directory.appending(path: "plain-file")
            try Data("#!/bin/sh\n".utf8).write(to: notExecutable)
            await #expect(throws: ProcessError.executableNotRunnable(notExecutable)) {
                try await locator.locate(name: "tool", override: notExecutable, environment: environment)
            }

            await #expect(throws: ProcessError.executableNotRunnable(onPath)) {
                try await locator.locate(name: "tool", override: onPath, environment: environment)
            }

            let relative = URL(filePath: "relative/tool", relativeTo: nil)
            await #expect(throws: ProcessError.self) {
                try await locator.locate(name: "tool", override: relative, environment: environment)
            }
        }
    }

    @Test func searchesPathInOrder() async throws {
        try await withTemporaryDirectory { directory in
            let first = directory.appending(path: "first", directoryHint: .isDirectory)
            let second = directory.appending(path: "second", directoryHint: .isDirectory)
            let third = directory.appending(path: "third", directoryHint: .isDirectory)
            // first には実行できないファイル、second には同じ名前のディレクトリ、third に実行ファイル
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: first.appending(path: "tool"))
            try FileManager.default.createDirectory(
                at: second.appending(path: "tool", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
            let expected = try makeTool("tool", version: "tool 3.0", in: third)
            let fourth = directory.appending(path: "fourth", directoryHint: .isDirectory)
            try makeTool("tool", version: "tool 4.0", in: fourth)

            let located = try await locator(in: directory)
                .locate(name: "tool", override: nil, environment: environment(path: [first, second, third, fourth]))

            #expect(located?.url == expected)
            #expect(located?.source == .searchPath)
            #expect(located?.version == "tool 3.0")
        }
    }

    @Test func skipsEmptyAndRelativePathEntries() async throws {
        try await withTemporaryDirectory { directory in
            let bin = directory.appending(path: "bin", directoryHint: .isDirectory)
            let expected = try makeTool("tool", version: "tool 1.0", in: bin)
            let environment = ProcessEnvironment(["PATH": "::relative:.:\(pathString(bin))"])

            let located = try await locator(in: directory).locate(name: "tool", override: nil, environment: environment)

            #expect(located?.url == expected)
        }
    }

    @Test func returnsNilWhenNotFound() async throws {
        try await withTemporaryDirectory { directory in
            let bin = directory.appending(path: "bin", directoryHint: .isDirectory)
            try makeTool("other", version: "other 1.0", in: bin)
            let locator = locator(in: directory)

            #expect(try await locator.locate(name: "tool", override: nil, environment: environment(path: [bin])) == nil)
            #expect(try await locator.locate(name: "tool", override: nil, environment: ProcessEnvironment()) == nil)
            // 名前に / を含むときは探さない
            #expect(try await locator.locate(name: "bin/other", override: nil, environment: environment(path: [directory])) == nil)
            #expect(try await locator.locate(name: "", override: nil, environment: environment(path: [bin])) == nil)
        }
    }

    // MARK: 版

    @Test func versionIsTheFirstNonEmptyLine() async throws {
        try await withTemporaryDirectory { directory in
            let tool = try makeTool("tool", version: "tool version 1.2.3", in: directory)

            #expect(try await locator(in: directory).version(of: tool, environment: environment(path: [])) == "tool version 1.2.3")
        }
    }

    @Test func versionFromStandardErrorWhenStandardOutputIsEmpty() async throws {
        try await withTemporaryDirectory { directory in
            let tool = try writeExecutable("#!/bin/sh\necho 'legacy 0.9' >&2\n", named: "legacy", in: directory)

            #expect(try await locator(in: directory).version(of: tool, environment: environment(path: [])) == "legacy 0.9")
        }
    }

    @Test func versionIsNilWhenTheToolFails() async throws {
        try await withTemporaryDirectory { directory in
            let failing = try writeExecutable("#!/bin/sh\necho 'unknown option'\nexit 2\n", named: "failing", in: directory)
            let silent = try writeExecutable("#!/bin/sh\nexit 0\n", named: "silent", in: directory)
            let locator = locator(in: directory)

            #expect(try await locator.version(of: failing, environment: environment(path: [])) == nil)
            #expect(try await locator.version(of: silent, environment: environment(path: [])) == nil)
            // 版が取れなくても、探索は失敗にしない
            let located = try await locator.locate(name: "failing", override: nil, environment: environment(path: [directory]))
            #expect(located?.url == failing)
            #expect(located?.version == nil)
        }
    }

    @Test func versionTimesOutAndTerminatesTheProcessGroup() async throws {
        try await withTemporaryDirectory { directory in
            let pidFile = PIDFile(in: directory)
            defer { pidFile.killRemaining() }
            let slow = try writeExecutable(
                """
                #!/bin/sh
                echo $$ >> "$PIDFILE"
                /bin/sleep 60 & echo $! >> "$PIDFILE"
                wait
                """,
                named: "slow",
                in: directory
            )
            // 負荷が高いときでも、タイムアウトの前に 2 つの pid が書かれるよう長めにする
            let locator = locator(in: directory, versionTimeout: .seconds(2))

            let start = ContinuousClock.now
            let located = try await locator.locate(
                name: "slow",
                override: nil,
                environment: environment(path: [directory], extra: ["PIDFILE": pidFile.path])
            )

            #expect(located?.url == slow)
            #expect(located?.version == nil)
            #expect(ContinuousClock.now - start < .seconds(20))
            #expect(pidFile.pids().count == 2)
            try await expectAllGone(pidFile.pids())
        }
    }

    @Test func passesTheEnvironmentToTheVersionCommand() async throws {
        try await withTemporaryDirectory { directory in
            // npm で入れた CLI のように、PATH から別のコマンドを探すスクリプト
            let helperDirectory = directory.appending(path: "helper", directoryHint: .isDirectory)
            try makeTool("node-like", version: "node-like 20", in: helperDirectory)
            let cli = try writeExecutable("#!/bin/sh\nexec node-like \"$@\"\n", named: "cli", in: directory)

            let located = try await locator(in: directory)
                .locate(name: "cli", override: nil, environment: environment(path: [directory, helperDirectory]))

            #expect(located?.url == cli)
            #expect(located?.version == "node-like 20")
        }
    }

    // MARK: git のシム

    @Test func gitShimIsNotUsedWhenXcodeSelectFails() async throws {
        try await withTemporaryDirectory { directory in
            let shimDirectory = directory.appending(path: "shim", directoryHint: .isDirectory)
            let shim = try makeTool("git", version: "git version (shim)", in: shimDirectory)
            let xcodeSelect = try makeXcodeSelect(printing: "xcode-select: error: unable to get active developer directory", status: 2, in: directory)
            let ranLog = directory.appending(path: "ran").path(percentEncoded: false)
            let other = directory.appending(path: "other", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let locator = locator(in: directory, gitShim: shim, xcodeSelect: xcodeSelect)

            // PATH になく、最後の候補のシムも使えない
            let notFound = try await locator.locate(
                name: "git",
                override: nil,
                environment: environment(path: [other], extra: ["RAN_LOG": ranLog])
            )
            #expect(notFound == nil)

            // PATH にシムがあっても飛ばし、後ろの git を使う
            let realDirectory = directory.appending(path: "real", directoryHint: .isDirectory)
            let real = try makeTool("git", version: "git version 2.50.0", in: realDirectory)
            let located = try await locator.locate(
                name: "git",
                override: nil,
                environment: environment(path: [shimDirectory, realDirectory], extra: ["RAN_LOG": ranLog])
            )
            #expect(located?.url == real)
            #expect(located?.source == .searchPath)

            // 手動指定がシムなら、PATH に戻らずに投げる
            await #expect(throws: ProcessError.executableNotRunnable(shim)) {
                try await locator.locate(
                    name: "git",
                    override: shim,
                    environment: environment(path: [realDirectory], extra: ["RAN_LOG": ranLog])
                )
            }

            // シムは一度も実行していない
            let ran = (try? String(contentsOfFile: ranLog, encoding: .utf8)) ?? ""
            #expect(!ran.contains(shim.path(percentEncoded: false)))
        }
    }

    @Test func gitShimIsNotUsedWhenTheDeveloperDirectoryIsMissing() async throws {
        try await withTemporaryDirectory { directory in
            let shim = try makeTool("git", version: "git version (shim)", in: directory.appending(path: "shim", directoryHint: .isDirectory))
            let xcodeSelect = try makeXcodeSelect(printing: pathString(directory.appending(path: "no-such-developer-dir")), in: directory)

            let located = try await locator(in: directory, gitShim: shim, xcodeSelect: xcodeSelect)
                .locate(name: "git", override: nil, environment: environment(path: []))

            #expect(located == nil)
        }
    }

    @Test func gitShimIsNotUsedWhenXcodeSelectIsMissing() async throws {
        try await withTemporaryDirectory { directory in
            let shim = try makeTool("git", version: "git version (shim)", in: directory.appending(path: "shim", directoryHint: .isDirectory))

            let located = try await locator(in: directory, gitShim: shim)
                .locate(name: "git", override: nil, environment: environment(path: []))

            #expect(located == nil)
        }
    }

    @Test func gitShimIsUsedWhenTheDeveloperToolsAreAvailable() async throws {
        try await withTemporaryDirectory { directory in
            let shimDirectory = directory.appending(path: "shim", directoryHint: .isDirectory)
            let shim = try makeTool("git", version: "git version 2.39.5 (Apple Git-154)", in: shimDirectory)
            let developerDirectory = directory.appending(path: "Developer", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: developerDirectory, withIntermediateDirectories: true)
            let xcodeSelect = try makeXcodeSelect(printing: pathString(developerDirectory), in: directory)
            let locator = locator(in: directory, gitShim: shim, xcodeSelect: xcodeSelect)

            // PATH になければ最後に使う
            let last = try await locator.locate(name: "git", override: nil, environment: environment(path: []))
            #expect(last?.url == shim)
            #expect(last?.source == .commandLineToolsShim)
            #expect(last?.version == "git version 2.39.5 (Apple Git-154)")

            // PATH にあれば、PATH の順のとおりに使う
            let onPath = try await locator.locate(name: "git", override: nil, environment: environment(path: [shimDirectory]))
            #expect(onPath?.url == shim)
            #expect(onPath?.source == .searchPath)

            // 手動指定でも使える
            let manual = try await locator.locate(name: "git", override: shim, environment: environment(path: []))
            #expect(manual?.source == .override)
        }
    }

    @Test func gitIsFoundOnPathBeforeTheShim() async throws {
        try await withTemporaryDirectory { directory in
            let shim = try makeTool("git", version: "git version (shim)", in: directory.appending(path: "shim", directoryHint: .isDirectory))
            let homebrew = directory.appending(path: "homebrew", directoryHint: .isDirectory)
            let expected = try makeTool("git", version: "git version 2.50.0", in: homebrew)
            // xcode-select がなくても、PATH の git にはかかわらない
            let located = try await locator(in: directory, gitShim: shim)
                .locate(name: "git", override: nil, environment: environment(path: [homebrew]))

            #expect(located?.url == expected)
            #expect(located?.version == "git version 2.50.0")
        }
    }

    @Test func cancellationIsThrown() async throws {
        try await withTemporaryDirectory { directory in
            let tool = try makeTool("tool", version: "tool 1.0", in: directory)
            let locator = locator(in: directory)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await locator.locate(name: "tool", override: tool, environment: ProcessEnvironment())
            }
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
        }
    }
}
