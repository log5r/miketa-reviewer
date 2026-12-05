import AgentClaudeCode
import AgentKit
import Foundation
import Testing

/// 版の範囲と `auth status` の読み方（設計書 6.8。T60）
struct ClaudeCodeDetectionTests {
    @Test func versionRangeStartsAtTheRecordedVersion() throws {
        let fixture = try ClaudeCodeFixture("text")
        // 最低版はコーデックの記録を採った版（計画 3 の M3）
        #expect(ClaudeCodeCompatibility.minimumVersion == AgentVersion(parsing: fixture.cliVersion))
        #expect(ClaudeCodeCompatibility.minimumVersion <= ClaudeCodeCompatibility.verifiedUpTo)
        #expect(ClaudeCodeCodec.thinkingDisplayMinimumVersion <= ClaudeCodeCompatibility.minimumVersion)
        #expect(ClaudeCodeCompatibility.evaluate(AgentVersion(parsing: "2.1.337 (Claude Code)")) == .verified)
        #expect(ClaudeCodeCompatibility.evaluate(AgentVersion([2, 1, 300]))
            == .tooOld(minimum: ClaudeCodeCompatibility.minimumVersion))
        #expect(ClaudeCodeCompatibility.evaluate(AgentVersion([9]))
            == .newerThanVerified(verifiedUpTo: ClaudeCodeCompatibility.verifiedUpTo))
        #expect(ClaudeCodeCompatibility.evaluate(nil) == .unknown)
    }

    @Test(arguments: [
        // ログイン済み。知らないフィールドとアカウントの情報を含む。方式（authMethod）は問わない（AG-29）
        (0, #"{"loggedIn":true,"authMethod":"claude.ai","email":"user@example.com","newField":{"x":[1]}}"#, AgentDetection.LoginState.loggedIn),
        (0, #"{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty"}"#, .loggedIn),
        // 未ログインは終了コード 1
        (1, #"{"loggedIn":false}"#, .notLoggedIn),
        (1, "Not logged in. Run claude auth login.", .notLoggedIn),
        (0, #"{"loggedIn":false}"#, .notLoggedIn),
        // 読めない、ほかの失敗
        (0, "logged in", .unknown),
        (0, #"{"status":"ok"}"#, .unknown),
        (2, "error: unknown command 'auth'", .unknown),
    ] as [(Int32, String, AgentDetection.LoginState)])
    func authStatusIsRead(exitCode: Int32, output: String, expected: AgentDetection.LoginState) {
        #expect(ClaudeCodeAuthStatus.loginState(exitCode: exitCode, standardOutput: Data(output.utf8)) == expected)
    }

    @Test func tooOldVersionIsNotStarted() async throws {
        let fake = try FakeAgent(steps: [])
        defer { fake.remove() }
        let old = AgentVersion([2, 1, 100])
        await #expect(throws: ClaudeCodeSessionError.versionTooOld(installed: old, minimum: ClaudeCodeCompatibility.minimumVersion)) {
            _ = try await fake.provider(version: old).startSession(fake.config)
        }
        // 起動していない
        #expect(fake.logEntries().isEmpty)
    }
}
