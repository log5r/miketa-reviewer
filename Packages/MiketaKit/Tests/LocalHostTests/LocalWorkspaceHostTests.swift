import Foundation
import LocalHost
import Testing
import WorkspaceKit

struct LocalWorkspaceHostTests {
    @Test func runsInNormalizedWorkspaceFolder() async throws {
        let host = try LocalWorkspaceHost(folder: URL(filePath: "/tmp"))
        #expect(host.workspaceID == WorkspaceID(normalizedPath: "/private/tmp"))

        // -P は物理パスを出す。作業ディレクトリが正規化したフォルダになっていることを確かめる
        let result = try await host.run(executable: URL(filePath: "/bin/pwd"), arguments: ["-P"])
        #expect(result.exitCode == 0)
        #expect(String(decoding: result.standardOutput, as: UTF8.self) == "/private/tmp\n")
    }
}
