import Foundation
import GitKit
import ProcessKit

/// `GitCommitting` の実装と `init`（設計書 5.1。仕様 GIT-04、GIT-09、GIT-10）
extension GitRepository: GitCommitting {
    public func commit(_ request: CommitRequest) async throws -> ObjectID {
        var arguments = ["commit", "-F", "-"]
        if request.amend {
            arguments.append("--amend")
        }
        if request.signOff {
            arguments.append("--signoff")
        }
        var command = GitCommand(arguments, access: .write, standardInput: Data(request.message.utf8))
        // フックと署名は時間がかかりうる（GIT-26）。ユーザーのキャンセルで止める
        command.timeout = nil
        _ = try await executor.run(command)
        let head = try await executor.run(GitCommand(["rev-parse", "--verify", "HEAD^{commit}"], access: .read))
        let text = String(decoding: head.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = ObjectID(hex: text) else {
            throw GitError.parseFailed(GitParseError(command: "rev-parse", offset: 0, reason: "object ID expected"))
        }
        return id
    }

    public func headCommitMessage() async throws -> String? {
        guard try await hasHeadCommit() else { return nil }
        let output = try await executor.run(GitCommand(["cat-file", "commit", "HEAD"], access: .read))
        // 見出しの後の空行から後がメッセージ
        let data = output.standardOutput
        guard let separator = data.firstRange(of: Data("\n\n".utf8)) else { return "" }
        return String(decoding: data[separator.upperBound...], as: UTF8.self)
    }

    public func mergeMessage() async throws -> String? {
        let file = location.gitDirectory.appending(path: "MERGE_MSG", directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: location.gitDirectory.appending(path: "MERGE_HEAD").path(percentEncoded: false)),
              let data = FileManager.default.contents(atPath: file.path(percentEncoded: false)) else {
            return nil
        }
        return Self.strippingComments(String(decoding: data, as: UTF8.self))
    }

    public func control(_ operation: InProgressOperation, _ action: OperationAction) async throws -> OperationOutcome {
        guard operation.supportedActions.contains(action) else {
            throw GitOperationError.unsupported(operation, action)
        }
        let verb = switch operation {
        case .merge: "merge"
        case .rebase: "rebase"
        case .cherryPick: "cherry-pick"
        case .revert: "revert"
        }
        let flag = switch action {
        case .continue: "--continue"
        case .abort: "--abort"
        case .skip: "--skip"
        }
        let pickHead = location.gitDirectory.appending(path: Self.pickHeadName(of: operation), directoryHint: .notDirectory)
        let before = try? Data(contentsOf: pickHead)
        var command = GitCommand([verb, flag], access: .write)
        // 続行はフックを動かしうる
        command.timeout = nil
        do {
            _ = try await executor.run(command)
        } catch GitError.commandFailed(let record) where action != .abort {
            // 次のコミットで競合して止まっても 0 以外で終わる。当てている途中のコミットが変わっていれば、進んで止まった
            guard let after = try? Data(contentsOf: pickHead), after != before else {
                throw GitError.commandFailed(record)
            }
            return .stopped
        }
        return Self.inProgressOperation(in: location.gitDirectory) == nil ? .finished : .stopped
    }

    /// 当てている途中のコミットを書くファイル
    static func pickHeadName(of operation: InProgressOperation) -> String {
        switch operation {
        case .merge: "MERGE_HEAD"
        case .rebase: "REBASE_HEAD"
        case .cherryPick: "CHERRY_PICK_HEAD"
        case .revert: "REVERT_HEAD"
        }
    }

    /// `#` で始まる行を除き、末尾の空白を取り除く
    static func strippingComments(_ message: String) -> String {
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("#") }
        var result = lines.joined(separator: "\n")
        while let last = result.last, last.isWhitespace {
            result.removeLast()
        }
        return result
    }

    // MARK: - init（仕様 GIT-10）

    /// `folder` で `git init` を実行する。既定のブランチ名は git の設定に従う
    public static func initialize(
        folder: URL,
        git: URL,
        environment: ProcessEnvironment,
        runner: any ProcessRunning = ProcessRunner(),
        configuration: GitRepositoryExecutor.Configuration = .init()
    ) async throws {
        let executor = GitRepositoryExecutor(
            repository: folder,
            git: git,
            environment: environment,
            runner: runner,
            configuration: configuration
        )
        _ = try await executor.run(GitCommand(["init", "-q"], access: .write))
    }
}
