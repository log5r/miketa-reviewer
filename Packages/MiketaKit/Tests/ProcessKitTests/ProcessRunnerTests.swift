import Foundation
import ProcessKit
import Testing

struct ProcessRunnerTests {
    @Test func returnsExitCode() async throws {
        let runner = ProcessRunner()
        let success = try await runner.run(executable: URL(filePath: "/usr/bin/true"))
        let failure = try await runner.run(executable: URL(filePath: "/usr/bin/false"))
        #expect(success.exitCode == 0)
        #expect(failure.exitCode == 1)
    }

    @Test func capturesStandardOutput() async throws {
        let result = try await ProcessRunner().run(
            executable: URL(filePath: "/bin/echo"),
            arguments: ["hello", "世界"]
        )
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "hello 世界\n")
    }
}
