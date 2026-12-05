import AgentClaudeCode
import AgentKit
import Foundation
import Testing

/// `FakeAgentCLI` の検出の応答と、アプリの UI テストの筋書き（設計書 6.8、10.2。T64）
@Suite(.timeLimit(.minutes(1)))
struct FakeAgentCLITests {
    private static func run(_ arguments: [String], environment: [String: String] = [:]) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = try FakeAgent.executable()
        process.arguments = arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// `--version` と `auth status` に、検出が使える形で応える
    @Test func answersDetection() throws {
        let (versionStatus, version) = try Self.run(["--version"])
        #expect(versionStatus == 0)
        #expect(AgentVersion(parsing: version) == ClaudeCodeCompatibility.minimumVersion)
        #expect(try AgentVersion(parsing: Self.run(["--version"], environment: ["FAKE_AGENT_VERSION": "2.0.1"]).1) == AgentVersion([2, 0, 1]))

        let (authStatus, auth) = try Self.run(["auth", "status"])
        #expect(ClaudeCodeAuthStatus.loginState(exitCode: authStatus, standardOutput: Data(auth.utf8)) == .loggedIn)
    }

    /// アプリの UI テストが使う筋書き（`Fixtures/ui-test-scenario.json`）で、1 ターンの応答が届く
    @Test func uiTestScenarioAnswersOneTurn() async throws {
        let url = try #require(Bundle.module.url(forResource: "ui-test-scenario", withExtension: "json", subdirectory: "Fixtures"))
        guard case .array(let steps)? = JSONValue(parsing: try Data(contentsOf: url)) else {
            Issue.record("The scenario is not a JSON array")
            return
        }
        let fake = try FakeAgent(steps: steps)
        defer { fake.remove() }
        let session = try await fake.provider().startSession(fake.config)
        var reader = EventReader(session)

        let turn = try await session.prompt([.text("Hello")])
        let ended = await reader.next(where: \.isTurnEnded)

        #expect(ended == .turnEnded(turn, .endTurn))
        #expect(reader.seen.contains(.messageChunk(ContentChunk(text: "Hello from the **fake agent**.", messageID: "msg_1"))))
        await session.close()
    }
}
