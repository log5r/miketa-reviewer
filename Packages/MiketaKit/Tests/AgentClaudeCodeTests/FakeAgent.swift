import AgentClaudeCode
import AgentKit
import Foundation
import ProcessKit
import Testing

/// `FakeAgentCLI` を `claude` の代わりに起動する準備（設計書 6.3）。一時ディレクトリに筋書きを置き、
/// 受け取った行の記録を読む
struct FakeAgent {
    let directory: URL
    let workingDirectory: URL
    let scenario: URL
    let log: URL

    /// ビルドの生成物の場所にある `FakeAgentCLI`。テストのリソースのバンドルから上へたどって探す
    /// （置き場所はビルドの方式で変わる。`.build/debug/` の直下や、`.xctest` の中など）
    static func executable() throws -> URL {
        var directory = Bundle.module.bundleURL
        for _ in 0..<6 {
            directory = directory.deletingLastPathComponent()
            let candidate = directory.appending(path: "FakeAgentCLI")
            if FileManager.default.isExecutableFile(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        Issue.record("FakeAgentCLI was not found near \(Bundle.module.bundleURL.path(percentEncoded: false))")
        throw CancellationError()
    }

    init(steps: [JSONValue]) throws {
        let base = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "FakeAgent-\(UUID().uuidString)", directoryHint: .isDirectory)
        directory = base.resolvingSymlinksInPath()
        workingDirectory = directory.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        scenario = directory.appending(path: "scenario.json")
        log = directory.appending(path: "log.jsonl")
        try JSONValue.array(steps).serialized().write(to: scenario)
    }

    /// 記録を筋書きにする。送った行は `expect`（種類と subtype）、受け取った行は `send` にする。
    /// 制御要求への応答の `request_id` は、アプリが振った ID に置き換える
    init(replaying fixture: ClaudeCodeFixture) throws {
        var steps: [JSONValue] = []
        for line in fixture.lines {
            guard let value = line.json else { continue }
            switch line.direction {
            case .input:
                let type = value["type"]?.stringValue ?? ""
                if let subtype = (value["request"] ?? value["response"])?["subtype"]?.stringValue {
                    steps.append(["expect": .string("\(type):\(subtype)")])
                } else {
                    steps.append(["expect": .string(type)])
                }
            case .output:
                steps.append(["send": Self.replacingResponseID(value)])
            case .error, .exit:
                continue
            }
        }
        try self.init(steps: steps)
    }

    private static func replacingResponseID(_ value: JSONValue) -> JSONValue {
        guard value["type"] == "control_response", case .object(var object) = value,
              case .object(var response)? = object["response"] else { return value }
        response["request_id"] = "$request_id"
        object["response"] = .object(response)
        return .object(object)
    }

    func provider(
        version: AgentVersion? = AgentVersion([2, 1, 337]),
        timing: ClaudeCodeSession.Timing = .init(initializeTimeout: .seconds(10), terminationGrace: .seconds(2))
    ) throws -> ClaudeCodeProvider {
        let executable = ClaudeCodeExecutable(
            url: try Self.executable(),
            environment: ProcessEnvironment([
                "PATH": "/usr/bin:/bin",
                "FAKE_AGENT_SCENARIO": scenario.path(percentEncoded: false),
                "FAKE_AGENT_LOG": log.path(percentEncoded: false),
            ]),
            version: version
        )
        return ClaudeCodeProvider(configuration: .init(locate: { executable }, timing: timing))
    }

    var config: AgentSessionConfig {
        AgentSessionConfig(workingDirectory: workingDirectory)
    }

    /// 記録の行（`arguments`、`line`、`childPID`）
    func logEntries() -> [JSONValue] {
        guard let data = try? Data(contentsOf: log) else { return [] }
        return data.split(separator: 0x0A).compactMap { JSONValue(parsing: Data($0)) }
    }

    var arguments: [String] {
        logEntries().first?["arguments"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    var currentDirectory: String? {
        logEntries().first?["cwd"]?.stringValue
    }

    /// CLI が受け取った行
    var received: [JSONValue] {
        logEntries().compactMap { $0["line"]?.stringValue.flatMap { JSONValue(parsing: Data($0.utf8)) } }
    }

    var childPID: Int32? {
        logEntries().lazy.compactMap { $0["childPID"]?.integerValue.map(Int32.init) }.first
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// 出来事の列を読み進める
struct EventReader {
    private var iterator: AsyncStream<AgentEvent>.Iterator
    private(set) var seen: [AgentEvent.Kind] = []

    init(_ session: any AgentSession) {
        iterator = session.events.makeAsyncIterator()
    }

    /// 条件を満たす出来事まで読み、それを返す。列が終わったら nil
    @discardableResult
    mutating func next(where predicate: (AgentEvent.Kind) -> Bool) async -> AgentEvent.Kind? {
        while let event = await iterator.next(isolation: nil) {
            seen.append(event.kind)
            if predicate(event.kind) { return event.kind }
        }
        return nil
    }

    /// 列の終わりまで読む
    mutating func drain() async {
        while let event = await iterator.next(isolation: nil) {
            seen.append(event.kind)
        }
    }
}

extension AgentEvent.Kind {
    var isTurnEnded: Bool {
        if case .turnEnded = self { true } else { false }
    }

    var isTerminated: Bool {
        if case .terminated = self { true } else { false }
    }

    var permissionRequest: PermissionRequest? {
        if case .permissionRequest(let request) = self { request } else { nil }
    }
}
