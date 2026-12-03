import Foundation
import GitKit

/// `GitBranching` の実装（設計書 5.1 の「T38 で決めたこと」。仕様 GIT-05）
extension GitRepository: GitBranching {
    public func branches() async throws -> [Ref] {
        let output = try await executor.run(GitCommand(
            ["for-each-ref", "--format=\(GitParser.refFormat)", "refs/heads/", "refs/remotes/"],
            access: .read
        ))
        do {
            return try GitParser.refs(output.standardOutput)
        } catch {
            throw GitError.parseFailed(error)
        }
    }

    public func isValidBranchName(_ name: String) async throws -> Bool {
        // 0 で終わり、出力が名前と同じときだけ（`@{-1}` などの展開を受け入れない）。`-` で始まる名前もここで断られる
        let output = try await executor.run(GitCommand(
            ["check-ref-format", "--branch", name],
            access: .read,
            acceptedExitCodes: [0, 128]
        ))
        guard output.exitCode == 0 else { return false }
        return String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .newlines) == name
    }

    public func switchBranch(_ name: String) async throws {
        try await requireValidBranchName(name)
        _ = try await executor.run(GitCommand(["switch", "--end-of-options", name], access: .write))
    }

    public func createBranch(_ name: String, switchingTo: Bool) async throws {
        try await requireValidBranchName(name)
        let arguments = switchingTo ? ["switch", "--create=\(name)"] : ["branch", name]
        _ = try await executor.run(GitCommand(arguments, access: .write))
    }

    private func requireValidBranchName(_ name: String) async throws {
        guard try await isValidBranchName(name) else {
            throw GitBranchError.invalidName(name)
        }
    }
}
