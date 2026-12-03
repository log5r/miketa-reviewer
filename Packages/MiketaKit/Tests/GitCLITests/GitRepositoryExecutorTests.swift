import Darwin
import Foundation
@testable import GitCLI
import ProcessKit
import Testing

/// 実際の git と偽の git で、`GitRepositoryExecutor` を確かめる（設計書 3.3、4.4、4.5）
struct GitRepositoryExecutorTests {
    // MARK: 環境変数と引数

    /// 環境変数と引数を標準出力と標準エラーに書く偽の git
    static let printingGit = """
        #!/bin/sh
        env
        printf '%s\\n' "$@" >&2
        """

    @Test func childReceivesTheSanitizedEnvironment() async throws {
        try await TemporaryRepository.with { repository in
            let fake = try repository.writeExecutable("git", Self.printingGit)
            var shell = repository.shellEnvironment
            shell["GIT_DIR"] = "/elsewhere/.git"
            shell["GIT_CONFIG_COUNT"] = "1"
            shell["GIT_CONFIG_KEY_0"] = "color.ui"
            shell["GIT_CONFIG_VALUE_0"] = "always"
            shell["GIT_CONFIG_PARAMETERS"] = "'core.pager'='less'"
            shell["LANG"] = "ja_JP.UTF-8"
            shell["LC_ALL"] = "ja_JP.UTF-8"
            shell["GIT_OPTIONAL_LOCKS"] = "1"
            let executor = repository.makeExecutor(git: fake, environment: shell)

            let read = try await executor.run(GitCommand(["status"], access: .read))
            let readVariables = Set(read.outputText.split(separator: "\n").map(String.init))
            #expect(readVariables.contains("LANG=en_US.UTF-8"))
            #expect(readVariables.contains("LC_ALL=en_US.UTF-8"))
            #expect(readVariables.contains("GIT_OPTIONAL_LOCKS=0"))
            #expect(readVariables.contains("GIT_TERMINAL_PROMPT=0"))
            #expect(readVariables.contains("GIT_EDITOR=true"))
            #expect(readVariables.contains("GIT_LITERAL_PATHSPECS=1"))
            #expect(readVariables.contains("GIT_CONFIG_NOSYSTEM=1"))
            #expect(!readVariables.contains { $0.hasPrefix("GIT_DIR=") })
            #expect(!readVariables.contains { $0.hasPrefix("GIT_CONFIG_COUNT=") || $0.hasPrefix("GIT_CONFIG_KEY_0=") })
            #expect(!readVariables.contains { $0.hasPrefix("GIT_CONFIG_PARAMETERS=") })
            #expect(String(decoding: read.standardError, as: UTF8.self) == "--no-pager\n-c\ncolor.ui=false\nstatus\n")

            let write = try await executor.run(GitCommand(["add", "x"], access: .write))
            let writeVariables = Set(write.outputText.split(separator: "\n").map(String.init))
            #expect(!writeVariables.contains { $0.hasPrefix("GIT_OPTIONAL_LOCKS=") })
            #expect(writeVariables.contains("LANG=en_US.UTF-8"))
        }
    }

    @Test func inheritedRepositoryVariablesDoNotRedirectGit() async throws {
        try await TemporaryRepository.with { repository in
            try await TemporaryRepository.with { other in
                try await repository.git(["config", "user.name", "Local"])
                var shell = repository.shellEnvironment
                shell["GIT_DIR"] = other.url.appending(path: ".git").path(percentEncoded: false)
                shell["GIT_WORK_TREE"] = other.url.path(percentEncoded: false)
                shell["GIT_CONFIG_COUNT"] = "1"
                shell["GIT_CONFIG_KEY_0"] = "user.name"
                shell["GIT_CONFIG_VALUE_0"] = "Injected"
                let executor = repository.makeExecutor(environment: shell)

                let topLevel = try await executor.run(GitCommand(["rev-parse", "--show-toplevel"], access: .read))
                #expect(topLevel.outputText == repository.url.path(percentEncoded: false).trimmingSuffixSlash + "\n")
                let name = try await executor.run(GitCommand(["config", "--get", "user.name"], access: .read))
                #expect(name.outputText == "Local\n")
            }
        }
    }

    @Test func repositoryColorAndPagerSettingsHaveNoEffect() async throws {
        try await TemporaryRepository.with { repository in
            let marker = repository.root.appending(path: "pager-ran")
            try await repository.git(["config", "color.ui", "always"])
            try await repository.git(["config", "core.pager", "touch '\(marker.path(percentEncoded: false))'; cat"])
            try await repository.git(["config", "pager.log", "true"])
            try repository.write("README.md", "hello\nworld\n")
            try repository.write("new.txt", "new\n")
            let executor = repository.makeExecutor()

            for arguments in [["diff"], ["log", "-p"], ["status"], ["branch"]] {
                let output = try await executor.run(GitCommand(arguments, access: .read))
                #expect(!output.standardOutput.isEmpty, "\(arguments) printed nothing")
                #expect(!output.standardOutput.contains(0x1B), "\(arguments) printed color")
            }
            #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
        }
    }

    @Test func standardInputIsPassed() async throws {
        try await TemporaryRepository.with { repository in
            let executor = repository.makeExecutor()
            let output = try await executor.run(
                GitCommand(["hash-object", "--stdin"], access: .read, standardInput: Data("hello\n".utf8))
            )
            #expect(output.outputText == "ce013625030ba8dba906f756967f9e9ca394464a\n")
        }
    }

    @Test func acceptedExitCodesAreNotFailures() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("README.md", "changed\n")
            let executor = repository.makeExecutor()
            let output = try await executor.run(
                GitCommand(["diff", "--quiet"], access: .read, acceptedExitCodes: [0, 1])
            )
            #expect(output.exitCode == 1)
            let error = await gitError {
                _ = try await executor.run(GitCommand(["diff", "--quiet"], access: .read))
            }
            guard case .commandFailed(let record) = error else {
                Issue.record("Expected commandFailed, got \(String(describing: error))")
                return
            }
            #expect(record.exitCode == 1)
        }
    }

    // MARK: 記録

    @Test func failureRecordHasArgumentsExitCodeAndStandardErrorButNoSecrets() async throws {
        try await TemporaryRepository.with { repository in
            var shell = repository.shellEnvironment
            shell["MIKETA_SECRET_TOKEN"] = "s3cr3t-value"
            let executor = repository.makeExecutor(environment: shell)
            let start = Date()
            let error = await gitError {
                _ = try await executor.run(GitCommand(
                    ["rev-parse", "--verify", "no-such-ref"],
                    access: .read,
                    origin: .background,
                    standardInput: Data("stdin-secret".utf8)
                ))
            }
            guard case .commandFailed(let record) = error else {
                Issue.record("Expected commandFailed, got \(String(describing: error))")
                return
            }
            #expect(record.arguments == ["--no-pager", "-c", "color.ui=false", "rev-parse", "--verify", "no-such-ref"])
            #expect(record.exitCode == 128)
            #expect(record.status == .exited(128))
            #expect(record.standardErrorText.contains("fatal"))
            #expect(record.executable == repository.git)
            #expect(record.workingDirectory == repository.url)
            #expect(record.origin == .background)
            #expect(record.startedAt.timeIntervalSince(start) > -1)
            #expect(record.duration > .zero)

            var dumped = ""
            dump(record, to: &dumped)
            for text in [String(reflecting: record), dumped, String(describing: error)] {
                #expect(!text.contains("s3cr3t-value"))
                #expect(!text.contains("MIKETA_SECRET_TOKEN"))
                #expect(!text.contains("stdin-secret"))
            }
        }
    }

    @Test func successReturnsTheRecordToo() async throws {
        try await TemporaryRepository.with { repository in
            let executor = repository.makeExecutor()
            let output = try await executor.run(GitCommand(["rev-parse", "HEAD"], access: .read))
            #expect(output.record.status == .exited(0))
            #expect(output.record.standardOutputTail == output.standardOutput)
            #expect(output.record.origin == .user)
        }
    }

    @Test func recordKeepsOnlyTheTailOfLongOutput() {
        let long = Data(repeating: 0x61, count: CommandRecord.tailLength + 10) + Data("end".utf8)
        let tail = CommandRecord.tail(of: long)
        #expect(tail.isTruncated)
        #expect(tail.bytes.count == CommandRecord.tailLength)
        #expect(tail.bytes.suffix(3) == Data("end".utf8))
        #expect(CommandRecord.tail(of: Data("short".utf8)) == (Data("short".utf8), false))
    }

    // MARK: index.lock

    @Test func retriesUntilTheIndexLockDisappears() async throws {
        try await TemporaryRepository.with { repository in
            let lock = repository.gitDirectory("index.lock")
            FileManager.default.createFile(atPath: lock.path(percentEncoded: false), contents: nil)
            try repository.write("new.txt", "new\n")
            let executor = repository.makeExecutor {
                $0.indexLockRetryCount = 50
                $0.indexLockRetryInterval = .milliseconds(50)
            }
            let remover = Task {
                try await Task.sleep(for: .milliseconds(300))
                try FileManager.default.removeItem(at: lock)
            }
            _ = try await executor.run(GitCommand(["add", "new.txt"], access: .write))
            try await remover.value
            #expect(try await repository.git(["ls-files", "new.txt"]) == "new.txt\n")
        }
    }

    @Test func failsWhenTheIndexLockStays() async throws {
        try await TemporaryRepository.with { repository in
            let lock = repository.gitDirectory("index.lock")
            FileManager.default.createFile(atPath: lock.path(percentEncoded: false), contents: nil)
            try repository.write("new.txt", "new\n")
            let attempts = Recorder<Int>()
            let executor = repository.makeExecutor(runner: CountingRunner(attempts: attempts)) {
                $0.indexLockRetryCount = 3
                $0.indexLockRetryInterval = .milliseconds(10)
            }
            let error = await gitError {
                _ = try await executor.run(GitCommand(["add", "new.txt"], access: .write))
            }
            guard case .commandFailed(let record) = error else {
                Issue.record("Expected commandFailed, got \(String(describing: error))")
                return
            }
            #expect(record.exitCode == 128)
            #expect(record.standardErrorText.contains("index.lock': File exists"))
            #expect(attempts.values.count == 4)
        }
    }

    @Test func otherFailuresAreNotRetried() async throws {
        let attempts = Recorder<String>()
        let runner = FakeRunner { name, _ in
            attempts.append(name)
            return CommandResult(status: .exited(1), standardOutput: Data(), standardError: Data("error: other\n".utf8))
        }
        let executor = GitRepositoryExecutor(
            repository: URL(filePath: "/repo"),
            git: URL(filePath: "/usr/bin/git"),
            environment: ProcessEnvironment(),
            runner: runner
        )
        let error = await gitError { _ = try await executor.run(GitCommand(["add", "x"], access: .write)) }
        guard case .commandFailed = error else {
            Issue.record("Expected commandFailed, got \(String(describing: error))")
            return
        }
        #expect(attempts.values == ["x"])
    }

    // MARK: 直列化

    @Test func writesDoNotOverlap() async throws {
        let events = Recorder<String>()
        let runner = FakeRunner { name, _ in
            events.append("start \(name)")
            try await Task.sleep(for: .milliseconds(20))
            events.append("end \(name)")
            return FakeRunner.success()
        }
        let executor = GitRepositoryExecutor(
            repository: URL(filePath: "/repo"),
            git: URL(filePath: "/usr/bin/git"),
            environment: ProcessEnvironment(),
            runner: runner
        )
        try await withThrowingTaskGroup { group in
            for index in 0..<8 {
                group.addTask { _ = try await executor.run(GitCommand(["add", "\(index)"], access: .write)) }
            }
            try await group.waitForAll()
        }
        let values = events.values
        #expect(values.count == 16)
        for pair in stride(from: 0, to: values.count, by: 2) {
            let name = values[pair].dropFirst("start ".count)
            #expect(values[pair].hasPrefix("start "))
            #expect(values[pair + 1] == "end \(name)")
        }
    }

    @Test func readsRunWhileAWriteIsRunning() async throws {
        let writeStarted = Gate()
        let finishWrite = Gate()
        let runner = FakeRunner { name, _ in
            if name == "write" {
                writeStarted.open()
                try await finishWrite.wait()
            }
            return FakeRunner.success(name)
        }
        let executor = GitRepositoryExecutor(
            repository: URL(filePath: "/repo"),
            git: URL(filePath: "/usr/bin/git"),
            environment: ProcessEnvironment(),
            runner: runner
        )
        let write = Task { try await executor.run(GitCommand(["write"], access: .write)) }
        try await writeStarted.wait()
        let read = try await executor.run(GitCommand(["read"], access: .read))
        #expect(read.outputText == "read")
        finishWrite.open()
        #expect(try await write.value.outputText == "write")
    }

    @Test func cancelledWaitingWriteDoesNotRun() async throws {
        let firstStarted = Gate()
        let finishFirst = Gate()
        let started = Recorder<String>()
        let runner = FakeRunner { name, _ in
            started.append(name)
            if name == "first" {
                firstStarted.open()
                try await finishFirst.wait()
            }
            return FakeRunner.success()
        }
        let executor = GitRepositoryExecutor(
            repository: URL(filePath: "/repo"),
            git: URL(filePath: "/usr/bin/git"),
            environment: ProcessEnvironment(),
            runner: runner
        )
        let first = Task { try await executor.run(GitCommand(["first"], access: .write)) }
        try await firstStarted.wait()
        let second = Task { try await executor.run(GitCommand(["second"], access: .write)) }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel()
        finishFirst.open()
        _ = try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        let third = try await executor.run(GitCommand(["third"], access: .write))
        #expect(third.exitCode == 0)
        #expect(started.values == ["first", "third"])
    }

    // MARK: キャンセル、タイムアウト、進捗

    @Test func cancellationTerminatesTheProcessGroup() async throws {
        try await TemporaryRepository.with { repository in
            let pidFile = repository.root.appending(path: "pids")
            let fake = try repository.writeExecutable("git", """
                #!/bin/sh
                echo $$ >> '\(pidFile.path(percentEncoded: false))'
                sleep 60 & echo $! >> '\(pidFile.path(percentEncoded: false))'
                wait
                """)
            let executor = repository.makeExecutor(git: fake)
            let task = Task { try await executor.run(GitCommand(["fetch"], access: .write, timeout: nil)) }
            try await eventually { pids(in: pidFile).count == 2 }
            let running = pids(in: pidFile)
            defer { running.filter(isAlive).forEach { kill($0, SIGKILL) } }

            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            try await eventually { running.allSatisfy { !isAlive($0) } }
            #expect(running.allSatisfy { !isAlive($0) })
        }
    }

    @Test func timeoutIsAProcessFailureWithARecord() async throws {
        try await TemporaryRepository.with { repository in
            let fake = try repository.writeExecutable("git", "#!/bin/sh\nexec sleep 30\n")
            let executor = repository.makeExecutor(git: fake)
            let error = await gitError {
                _ = try await executor.run(GitCommand(["status"], access: .read, timeout: .seconds(1)))
            }
            guard case .processFailed(.timedOut(let timeout), let record) = error else {
                Issue.record("Expected a timeout, got \(String(describing: error))")
                return
            }
            #expect(timeout == .seconds(1))
            #expect(record.status == nil)
            #expect(record.arguments.last == "status")
        }
    }

    @Test func progressLinesArrive() async throws {
        try await TemporaryRepository.with { repository in
            let fake = try repository.writeExecutable("git", #"""
                #!/bin/sh
                printf 'Receiving objects:  50%% (1/2)\rReceiving objects: 100%% (2/2), done.\n' >&2
                printf 'Resolving deltas: 100%%\r\n' >&2
                echo done
                """#)
            let lines = Recorder<String>()
            let executor = repository.makeExecutor(git: fake)
            let output = try await executor.run(GitCommand(["fetch"], access: .write, timeout: nil) {
                lines.append(String(decoding: $0, as: UTF8.self))
            })
            #expect(lines.values == [
                "Receiving objects:  50% (1/2)", "Receiving objects: 100% (2/2), done.", "Resolving deltas: 100%",
            ])
            #expect(output.outputText == "done\n")
        }
    }

    @Test func realGitReportsProgressWhenAsked() async throws {
        try await TemporaryRepository.with { repository in
            let remote = repository.root.appending(path: "remote.git")
            try await repository.git(["init", "-q", "--bare", remote.path(percentEncoded: false)])
            let lines = Recorder<String>()
            let executor = repository.makeExecutor()
            _ = try await executor.run(GitCommand(
                ["push", "--progress", remote.path(percentEncoded: false), "main"],
                access: .write,
                timeout: nil
            ) {
                lines.append(String(decoding: $0, as: UTF8.self))
            })
            #expect(lines.values.contains { $0.hasPrefix("Writing objects:") })
            #expect(!lines.values.contains { $0.contains("\r") || $0.contains("\n") })
        }
    }
}

/// 実際の実行を数える
private struct CountingRunner: ProcessRunning {
    let attempts: Recorder<Int>
    let runner = ProcessRunner()

    func run(_ spec: CommandSpec, limits: OutputLimits, timeout: Duration?) async throws -> CommandResult {
        attempts.append(attempts.values.count)
        return try await runner.run(spec, limits: limits, timeout: timeout)
    }
}

extension String {
    /// 末尾の `/` を除く
    var trimmingSuffixSlash: String {
        hasSuffix("/") ? String(dropLast()) : self
    }
}
