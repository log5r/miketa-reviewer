import Darwin
import Foundation
import ProcessKit
import Testing

/// 終了コード、出力、標準入力、作業ディレクトリ、環境、起動の失敗
struct ProcessRunnerTests {
    let runner = ProcessRunner()

    @Test func returnsExitCodeAndBothOutputs() async throws {
        let result = try await runner.run(shell("printf 'out 出力'; printf 'err' >&2; exit 3"))
        #expect(result.status == .exited(3))
        #expect(!result.isSuccess)
        #expect(result.standardOutputText == "out 出力")
        #expect(result.standardErrorText == "err")
        #expect(!result.isStandardErrorTruncated)

        let success = try await runner.run(shell("exit 0"))
        #expect(success.status == .exited(0))
        #expect(success.isSuccess)
        #expect(success.standardOutput.isEmpty)
    }

    @Test func returnsSignalWithoutThrowing() async throws {
        let result = try await runner.run(shell("kill -KILL $$"))
        #expect(result.status == .signaled(SIGKILL))
        #expect(!result.isSuccess)
    }

    @Test func readsLargeOutputOnBothStreamsConcurrently() async throws {
        // tee は標準出力と標準エラーに交互に書く。片方ずつ読むと、パイプが詰まって止まる
        let result = try await runner.run(shell("seq 1 200000 | tee /dev/stderr"))
        let expected = (1...200_000).map { "\($0)\n" }.joined()
        #expect(result.status == .exited(0))
        #expect(result.standardOutputText == expected)
        #expect(result.standardErrorText == expected)
    }

    // MARK: 標準入力

    @Test func passesStandardInput() async throws {
        let text = "1 行目\n二行目 with spaces\n"
        let result = try await runner.run(
            CommandSpec(
                executable: URL(filePath: "/bin/cat"),
                environment: testEnvironment,
                workingDirectory: URL(filePath: NSTemporaryDirectory()),
                standardInput: Data(text.utf8)
            )
        )
        #expect(result.standardOutputText == text)
    }

    @Test func passesLargeStandardInput() async throws {
        let input = Data((0..<(4 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let result = try await runner.run(shell("cat", input: input))
        #expect(result.standardOutput == input)
    }

    @Test func nilStandardInputIsDevNull() async throws {
        // 標準入力がアプリから継承されていれば、cat は読み続けて終わらない。/dev/null ならすぐに終わる
        let result = try await runner.run(shell("cat; test -c /dev/stdin && echo character-device"))
        #expect(result.status == .exited(0))
        #expect(result.standardOutputText == "character-device\n")
    }

    @Test func childThatDoesNotReadStandardInputDoesNotKillTheApp() async throws {
        // パイプで渡すと、ここで SIGPIPE によりテストのプロセスが終了する（設計書 4.1）
        let input = Data(repeating: 0x41, count: 4 * 1024 * 1024)
        let ignored = try await runner.run(shell("exit 0", input: input))
        #expect(ignored.status == .exited(0))

        let partial = try await runner.run(shell("head -c 10", input: input))
        #expect(partial.standardOutput == Data(repeating: 0x41, count: 10))
    }

    // MARK: 作業ディレクトリと環境

    @Test func runsInWorkingDirectory() async throws {
        try await withTemporaryDirectory { directory in
            let result = try await runner.run(shell("pwd -P", in: directory))
            // resolvingSymlinksInPath は /private を外すので、realpath で物理パスを求める
            let expected = try #require(realpath(directory.path(percentEncoded: false), nil))
            defer { free(expected) }
            #expect(result.standardOutputText == String(cString: expected) + "\n")
        }
    }

    @Test func passesOnlyTheGivenEnvironment() async throws {
        // テストのプロセスには HOME がある。子プロセスに漏れないことを確かめる
        #expect(ProcessInfo.processInfo.environment["HOME"] != nil)

        let environment = ProcessEnvironment([
            "PATH": "/usr/bin:/bin",
            "MIKETA_VALUE": "値 with spaces=and equals",
            "EMPTY": "",
        ])
        let result = try await runner.run(
            CommandSpec(
                executable: URL(filePath: "/usr/bin/env"),
                environment: environment,
                workingDirectory: URL(filePath: NSTemporaryDirectory())
            )
        )
        let lines = Set(result.standardOutputText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init))
        #expect(lines == ["PATH=/usr/bin:/bin", "MIKETA_VALUE=値 with spaces=and equals", "EMPTY="])
    }

    @Test func passesEmptyEnvironment() async throws {
        let result = try await runner.run(
            CommandSpec(
                executable: URL(filePath: "/usr/bin/env"),
                environment: ProcessEnvironment(),
                workingDirectory: URL(filePath: NSTemporaryDirectory())
            )
        )
        #expect(result.status == .exited(0))
        #expect(result.standardOutput.isEmpty)
    }

    @Test func invalidEnvironmentNameFailsToLaunch() async throws {
        // swift-subprocess は起動の前に名前を検査する。エラーのメッセージには値が入るので、写すときに捨てる
        let spec = CommandSpec(
            executable: URL(filePath: "/usr/bin/true"),
            environment: ProcessEnvironment(["A=B": "secret"]),
            workingDirectory: URL(filePath: NSTemporaryDirectory())
        )
        await #expect(throws: ProcessError.launchFailed(errno: nil)) {
            try await runner.run(spec)
        }
    }

    // MARK: 起動の失敗

    @Test func missingExecutableIsNotFound() async throws {
        let executable = URL(filePath: "/nonexistent-\(UUID().uuidString)/tool")
        let spec = CommandSpec(
            executable: executable,
            environment: testEnvironment,
            workingDirectory: URL(filePath: NSTemporaryDirectory())
        )
        await #expect(throws: ProcessError.executableNotFound(executable)) {
            try await runner.run(spec)
        }
    }

    @Test(arguments: ["no-permission", "directory", "missing-interpreter"])
    func unrunnableExecutableIsNotRunnable(kind: String) async throws {
        try await withTemporaryDirectory { directory in
            let executable: URL
            switch kind {
            case "no-permission":
                executable = directory.appending(path: "tool")
                try Data("#!/bin/sh\necho hi\n".utf8).write(to: executable)
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: executable.path(percentEncoded: false))
            case "directory":
                executable = directory.appending(path: "folder", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: executable, withIntermediateDirectories: false)
            default:
                executable = directory.appending(path: "script")
                try Data("#!/nonexistent/interpreter\n".utf8).write(to: executable)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
            }
            let spec = CommandSpec(executable: executable, environment: testEnvironment, workingDirectory: directory)
            await #expect(throws: ProcessError.executableNotRunnable(executable)) {
                try await runner.run(spec)
            }
        }
    }

    @Test func missingWorkingDirectoryIsUnavailable() async throws {
        let directory = URL(filePath: NSTemporaryDirectory()).appending(path: "missing-\(UUID().uuidString)")
        let spec = shell("pwd", in: directory)
        await #expect(throws: ProcessError.workingDirectoryUnavailable(directory)) {
            try await runner.run(spec)
        }
    }

    @Test func fileAsWorkingDirectoryIsUnavailable() async throws {
        try await withTemporaryDirectory { directory in
            let file = directory.appending(path: "file")
            try Data().write(to: file)
            let spec = shell("pwd", in: file)
            await #expect(throws: ProcessError.workingDirectoryUnavailable(file)) {
                try await runner.run(spec)
            }
        }
    }

    // MARK: 呼び出し方

    @MainActor
    @Test func runsFromMainActor() async throws {
        let result = try await runner.run(shell("echo main"))
        #expect(result.standardOutputText == "main\n")
    }

    @Test func runsManyProcessesConcurrently() async throws {
        let outputs = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<32 {
                group.addTask {
                    try await runner.run(shell("echo \(index)")).standardOutputText
                }
            }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(outputs == Set((0..<32).map { "\($0)\n" }))
    }
}
