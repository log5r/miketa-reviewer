import Foundation
import GitKit

/// `GitRemoteOperating` の実装（設計書 5.1 の「T39 で決めたこと」。仕様 GIT-06、GIT-07、GIT-08、NFR-12）
extension GitRepository: GitRemoteOperating {
    public func remotes() async throws -> [String] {
        let output = try await executor.run(GitCommand(["remote"], access: .read))
        return String(decoding: output.standardOutput, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
    }

    public func fetch() -> AsyncThrowingStream<RemoteEvent, any Error> {
        remoteStream { onProgress, _ in
            try await runRemote(["fetch", "--all", "--progress"], isPush: false, onProgress: onProgress)
        }
    }

    public func pull() -> AsyncThrowingStream<RemoteEvent, any Error> {
        let gitDirectory = location.gitDirectory
        return remoteStream { onProgress, continuation in
            let before = Self.inProgressOperation(in: gitDirectory)
            do {
                try await runRemote(["pull", "--progress"], isPush: false, onProgress: onProgress)
            } catch GitError.commandFailed(let record) {
                // 競合で止まった（実行の前になかったマージかリベースが進行中になった）なら、失敗でなく停止
                guard let after = Self.inProgressOperation(in: gitDirectory), after != before else {
                    throw GitError.commandFailed(record)
                }
                continuation.yield(.stopped(after))
            }
        }
    }

    public func push(_ request: PushRequest) -> AsyncThrowingStream<RemoteEvent, any Error> {
        remoteStream { onProgress, _ in
            let destination = request.remoteBranch ?? request.branch
            try await requireValidBranchName(request.branch)
            try await requireValidBranchName(destination)
            var arguments = ["push", "--progress", "--porcelain"]
            if request.setsUpstream {
                arguments.append("--set-upstream")
            }
            if case .withLease(let expected) = request.force {
                arguments.append("--force-with-lease=refs/heads/\(destination):\(expected?.hex ?? "")")
            }
            arguments += ["--end-of-options", request.remote, "refs/heads/\(request.branch):refs/heads/\(destination)"]
            try await runRemote(arguments, isPush: true, onProgress: onProgress)
        }
    }

    // MARK: - 内部

    /// `work` を Task で走らせ、進捗をストリームに流す。消費をやめると Task を止め、git のプロセスグループが終わる
    private func remoteStream(
        _ work: @escaping @Sendable (
            _ onProgress: @escaping @Sendable (Data) -> Void,
            _ continuation: AsyncThrowingStream<RemoteEvent, any Error>.Continuation
        ) async throws -> Void
    ) -> AsyncThrowingStream<RemoteEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<RemoteEvent, any Error>.makeStream()
        let onProgress: @Sendable (Data) -> Void = { line in
            if let progress = RemoteProgress(parsing: String(decoding: line, as: UTF8.self)) {
                continuation.yield(.progress(progress))
            }
        }
        let task = Task {
            do {
                try await work(onProgress, continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// タイムアウトなしで実行し、分類できた失敗を `GitError.remoteFailed` にする
    private func runRemote(_ arguments: [String], isPush: Bool, onProgress: @escaping @Sendable (Data) -> Void) async throws {
        var command = GitCommand(arguments, access: .write, timeout: nil)
        command.onProgress = onProgress
        do {
            _ = try await executor.run(command)
        } catch GitError.commandFailed(let record) {
            if let failure = Self.classify(record, isPush: isPush) {
                throw GitError.remoteFailed(failure, record)
            }
            throw GitError.commandFailed(record)
        }
    }

    /// 標準エラーと標準出力の末尾から、失敗の原因を分類する（設計書 5.1）。分類できなければ nil
    static func classify(_ record: CommandRecord, isPush: Bool) -> RemoteFailure? {
        let text = String(decoding: record.standardErrorTail, as: UTF8.self)
            + "\n" + String(decoding: record.standardOutputTail, as: UTF8.self)
        func contains(_ needles: [String]) -> Bool {
            needles.contains { text.contains($0) }
        }
        if contains(["Host key verification failed", "REMOTE HOST IDENTIFICATION HAS CHANGED", "host key is known"]) {
            return .authentication(.hostKey)
        }
        if contains(["Permission denied (publickey", "Permission denied, please try again", "Too many authentication failures"]) {
            return .authentication(.sshKey)
        }
        if contains(["could not read Username", "could not read Password", "Authentication failed", "Invalid username or password"]) {
            return .authentication(.httpsCredentials)
        }
        if isPush {
            if contains(["(stale info)"]) {
                return .pushRejected(.staleLease)
            }
            if contains(["(non-fast-forward)", "(fetch first)"]) {
                return .pushRejected(.nonFastForward)
            }
        }
        return nil
    }
}
