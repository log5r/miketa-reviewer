import Darwin
import Foundation
import ProcessKit
import Testing

/// テストの子プロセスに渡す最小の環境
let testEnvironment = ProcessEnvironment(["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])

/// `/bin/sh -c script` の指定を作る。追加の環境変数は `environment` で渡す
func shell(
    _ script: String,
    environment extra: [String: String] = [:],
    in directory: URL = URL(filePath: NSTemporaryDirectory()),
    input: Data? = nil
) -> CommandSpec {
    var environment = testEnvironment
    for (name, value) in extra {
        environment[name] = value
    }
    return CommandSpec(
        executable: URL(filePath: "/bin/sh"),
        arguments: ["-c", script],
        environment: environment,
        workingDirectory: directory,
        standardInput: input
    )
}

/// テストごとの一時ディレクトリ。`body` の後に消す
func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let url = URL(filePath: NSTemporaryDirectory())
        .appending(path: "ProcessKitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url)
}

/// 子プロセスが pid を書くファイル。テストの後に、書かれた pid が残っていれば KILL する
struct PIDFile {
    let url: URL

    init(in directory: URL) {
        url = directory.appending(path: "pids")
    }

    var path: String { url.path(percentEncoded: false) }

    /// 書かれた pid
    func pids() -> [pid_t] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
    }

    /// pid が `count` 個書かれるまで待つ
    func waitForPIDs(count: Int, timeout: Duration = .seconds(30)) async throws -> [pid_t] {
        try await eventually(timeout: timeout) { pids().count >= count }
        return pids()
    }

    /// 残ったプロセスを片付ける（テストが失敗したときのため）
    func killRemaining() {
        for pid in pids() where isAlive(pid) {
            kill(pid, SIGKILL)
        }
    }
}

/// プロセスが生きているか（ゾンビも生きているとみなす）
func isAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

/// 条件が満たされるまで確かめ直す。負荷が高いときでも安定するよう、上限は長めに取る
func eventually(
    timeout: Duration = .seconds(30),
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("The condition was not met within \(timeout)", sourceLocation: sourceLocation)
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// すべてのプロセスが消えるまで待ち、消えたことを確かめる
func expectAllGone(_ pids: [pid_t], sourceLocation: SourceLocation = #_sourceLocation) async throws {
    try await eventually(sourceLocation: sourceLocation) { pids.allSatisfy { !isAlive($0) } }
    for pid in pids {
        #expect(!isAlive(pid), "process \(pid) is still alive", sourceLocation: sourceLocation)
    }
}

extension CommandResult {
    var standardOutputText: String { String(decoding: standardOutput, as: UTF8.self) }
    var standardErrorText: String { String(decoding: standardError, as: UTF8.self) }
}
