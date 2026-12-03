import Darwin
import Foundation
import GitCLI
import ProcessKit
import Synchronization
import Testing

/// 複数の Task から足す記録
final class Recorder<Element: Sendable>: Sendable {
    private let storage = Mutex<[Element]>([])

    var values: [Element] { storage.withLock { $0 } }

    func append(_ value: Element) {
        storage.withLock { $0.append(value) }
    }
}

/// 一度だけ開く門。開くまで `wait` が待つ
final class Gate: Sendable {
    private let isOpen = Mutex(false)

    func open() {
        isOpen.withLock { $0 = true }
    }

    func wait() async throws {
        while !isOpen.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// 偽の実行。引数の最後を名前として `behavior` に渡し、その結果を返す
struct FakeRunner: ProcessRunning {
    let behavior: @Sendable (String, CommandSpec) async throws -> CommandResult

    func run(_ spec: CommandSpec, limits: OutputLimits, timeout: Duration?) async throws -> CommandResult {
        try await behavior(spec.arguments.last ?? "", spec)
    }

    static func success(_ output: String = "") -> CommandResult {
        CommandResult(status: .exited(0), standardOutput: Data(output.utf8), standardError: Data())
    }
}

/// プロセスが生きているか（ゾンビも生きているとみなす）
func isAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0 || errno == EPERM
}

/// 条件が満たされるまで確かめ直す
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

/// ファイルに書かれた pid
func pids(in file: URL) -> [pid_t] {
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
    return text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
}

extension GitOutput {
    var outputText: String { String(decoding: standardOutput, as: UTF8.self) }
}

extension CommandRecord {
    var standardErrorText: String { String(decoding: standardErrorTail, as: UTF8.self) }
}

/// 投げられた `GitError` を取り出す
func gitError(_ body: () async throws -> Void) async -> GitError? {
    do {
        try await body()
        return nil
    } catch let error as GitError {
        return error
    } catch {
        Issue.record("Unexpected error: \(error)")
        return nil
    }
}
