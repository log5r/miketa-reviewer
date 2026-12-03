import Darwin
import Foundation
import GitKit
import os

/// `SnapshotStore` の実装（設計書 5.4。仕様 10.7、RV-01、NFR-07）。
///
/// 本物のインデックスを複製した一時インデックスに作業ツリー全体を入れ、ツリーとコミットを作り、隠し参照に置く。
/// ユーザーのインデックス、HEAD、ブランチ、スタッシュには触れない。記録の git 実行ではフックを動かさない。
public struct GitSnapshotStore: SnapshotStore {
    /// 記録の設定
    public struct Configuration: Sendable, Hashable {
        /// これを超える未追跡ファイルは記録しない（バイト）
        public var untrackedSizeLimit: Int64
        /// アプリ専用の除外（gitignore の形。設計書 7.1 の `snapshot-exclude`）。nil かファイルがなければ使わない
        public var excludeFile: URL?

        /// 既定のサイズの上限（10 MiB。設計書 5.4）
        public static let defaultUntrackedSizeLimit: Int64 = 10 * 1024 * 1024

        public init(untrackedSizeLimit: Int64 = Self.defaultUntrackedSizeLimit, excludeFile: URL? = nil) {
            self.untrackedSizeLimit = untrackedSizeLimit
            self.excludeFile = excludeFile
        }
    }

    public let location: RepositoryLocation
    public let executor: GitRepositoryExecutor
    public let configuration: Configuration

    /// 記録の git 実行に付ける設定（フックと split index を止める）
    static let recordingConfiguration: [(key: String, value: String)] = [
        ("core.hooksPath", "/dev/null"),
        ("core.splitIndex", "false"),
    ]

    /// 記録のコミットの作者とコミッタ
    static let identity = [
        "GIT_AUTHOR_NAME": "MiketaReviewer",
        "GIT_AUTHOR_EMAIL": "miketa@invalid",
        "GIT_COMMITTER_NAME": "MiketaReviewer",
        "GIT_COMMITTER_EMAIL": "miketa@invalid",
    ]

    /// 参照の連番の衝突でやり直す回数
    static let refCreationAttempts = 3

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit", category: "GitCLI.snapshot")

    public init(location: RepositoryLocation, executor: GitRepositoryExecutor, configuration: Configuration = .init()) {
        self.location = location
        self.executor = executor
        self.configuration = configuration
    }

    // MARK: - 場所

    /// 一時インデックスを置くディレクトリ（ワークツリーごとの git ディレクトリの `miketa/`）
    var temporaryDirectory: URL {
        location.gitDirectory.appending(path: "miketa", directoryHint: .isDirectory)
    }

    /// 参照の名前のワークツリーの識別子。主ワークツリーは `main`、それ以外は `.git/worktrees/` の下の名前
    var worktreeID: String {
        let gitDirectory = location.gitDirectory.standardizedFileURL.path(percentEncoded: false)
        let common = location.commonGitDirectory.standardizedFileURL.path(percentEncoded: false)
        if Self.trimmingSlash(gitDirectory) == Self.trimmingSlash(common) {
            return "main"
        }
        return location.gitDirectory.lastPathComponent
    }

    /// 同じワークツリーと範囲の参照の接頭辞
    func refPrefix(for scope: SnapshotScope) -> String {
        "refs/miketa/\(worktreeID)/\(scope.component)/"
    }

    private static func trimmingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: - 記録

    public func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot {
        try await executor.withWriteAccess { writer in
            try await record(kind, scope: scope, writer: writer)
        }
    }

    private func record(_ kind: SnapshotKind, scope: SnapshotScope, writer: GitRepositoryExecutor.WriteScope) async throws -> Snapshot {
        let index = try makeTemporaryIndex()
        defer { try? FileManager.default.removeItem(at: index) }
        let indexEnvironment = ["GIT_INDEX_FILE": index.path(percentEncoded: false)]

        // 1. 追跡中のファイルの変更
        _ = try await writer.run(command(["add", "-u"], environment: indexEnvironment))

        // 2. 未追跡のファイル。ネストしたリポジトリと大きなファイルを除く
        var listArguments = ["ls-files", "-z", "-o", "--exclude-standard"]
        if let excludeFile = configuration.excludeFile, FileManager.default.fileExists(atPath: excludeFile.path(percentEncoded: false)) {
            listArguments.append("--exclude-from=\(excludeFile.path(percentEncoded: false))")
        }
        let listed = try await writer.run(command(listArguments, environment: indexEnvironment))
        let untracked: [RepoPath]
        do {
            untracked = try GitParser.paths(listed.standardOutput)
        } catch {
            throw GitError.parseFailed(error)
        }
        let (included, excluded) = partition(untracked)
        if !included.isEmpty {
            _ = try await writer.run(command(
                ["add", "--pathspec-from-file=-", "--pathspec-file-nul"],
                environment: indexEnvironment,
                standardInput: GitRepository.nulSeparated(included)
            ))
        }

        // 3. ツリーとコミット
        let tree = try Self.objectID(of: try await writer.run(command(["write-tree"], environment: indexEnvironment)), command: "write-tree")
        let head = try await headCommit(writer: writer)
        var commitArguments = ["commit-tree", tree.hex]
        if let head {
            commitArguments += ["-p", head.hex]
        }
        commitArguments += ["-F", "-"]
        let message = Self.message(kind: kind, scope: scope, mergeHead: mergeHead(), excluded: excluded)
        let commit = try Self.objectID(
            of: try await writer.run(command(commitArguments, environment: Self.identity, standardInput: Data(message.utf8))),
            command: "commit-tree"
        )

        // 4. 参照。連番が重なったら読み直す
        var attempt = 0
        while true {
            attempt += 1
            let refName = refPrefix(for: scope) + Self.refComponent(number: try await nextNumber(scope: scope, writer: writer), kind: kind)
            do {
                _ = try await writer.run(command(["update-ref", refName, commit.hex, ""]))
                return Snapshot(refName: refName, commit: commit, kind: kind, scope: scope, excluded: excluded)
            } catch GitError.commandFailed(let record) where attempt < Self.refCreationAttempts
                && record.standardErrorTail.range(of: Data("reference already exists".utf8)) != nil {
                Self.logger.notice("Snapshot ref \(refName, privacy: .public) already exists; retrying")
            }
        }
    }

    /// 記録の 1 回の git 実行
    private func command(_ arguments: [String], environment: [String: String] = [:], standardInput: Data? = nil) -> GitCommand {
        var command = GitCommand(arguments, access: .write, origin: .background, standardInput: standardInput)
        command.environment = environment
        command.configuration = Self.recordingConfiguration
        return command
    }

    /// 本物のインデックスを複製した一時インデックス。本物がなければ、まだないパスを返す（空から始める）
    private func makeTemporaryIndex() throws -> URL {
        let directory = temporaryDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = directory.appending(path: "index-\(getpid())-\(UUID().uuidString)", directoryHint: .notDirectory)
        let real = location.gitDirectory.appending(path: "index", directoryHint: .notDirectory)
        if FileManager.default.fileExists(atPath: real.path(percentEncoded: false)) {
            try FileManager.default.copyItem(at: real, to: index)
        }
        return index
    }

    /// 未追跡ファイルを、記録するものと除くものに分ける
    func partition(_ paths: [RepoPath]) -> (included: [RepoPath], excluded: [SnapshotExclusion]) {
        var included: [RepoPath] = []
        var excluded: [SnapshotExclusion] = []
        for path in paths {
            if path.bytes.last == UInt8(ascii: "/") {
                excluded.append(SnapshotExclusion(path: path, reason: .nestedRepository))
                continue
            }
            // 一覧の後に消えたものは記録しない（add が失敗するため）
            guard let info = GitRepository.lstatInfo(of: path, in: location.workTree) else { continue }
            let size = Int64(info.st_size)
            if size > configuration.untrackedSizeLimit {
                excluded.append(SnapshotExclusion(path: path, reason: .tooLarge(size: size)))
            } else {
                included.append(path)
            }
        }
        return (included, excluded)
    }

    private func headCommit(writer: GitRepositoryExecutor.WriteScope) async throws -> ObjectID? {
        var command = command(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])
        command.acceptedExitCodes = [0, 1]
        let output = try await writer.run(command)
        guard output.exitCode == 0 else { return nil }
        return try Self.objectID(of: output, command: "rev-parse")
    }

    /// 進行中のマージの相手（`MERGE_HEAD` の 1 行目）
    private func mergeHead() -> ObjectID? {
        let file = location.gitDirectory.appending(path: "MERGE_HEAD", directoryHint: .notDirectory)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline).first.flatMap { ObjectID(hex: $0) }
    }

    /// 同じワークツリーと範囲の参照の連番の最大に 1 を足したもの
    private func nextNumber(scope: SnapshotScope, writer: GitRepositoryExecutor.WriteScope) async throws -> Int {
        let prefix = refPrefix(for: scope)
        let output = try await writer.run(command(["for-each-ref", "--format=%(refname)", prefix]))
        let names = String(decoding: output.standardOutput, as: UTF8.self).split(whereSeparator: \.isNewline)
        let numbers = names.compactMap { name -> Int? in
            guard name.hasPrefix(prefix) else { return nil }
            return Int(name.dropFirst(prefix.count).prefix { $0.isASCII && $0.isNumber })
        }
        return (numbers.max() ?? 0) + 1
    }

    // MARK: - 形

    /// 参照の名前の最後の要素（`000001-pre-discard`）
    static func refComponent(number: Int, kind: SnapshotKind) -> String {
        let digits = String(number)
        return String(repeating: "0", count: max(0, 6 - digits.count)) + digits + "-" + kind.rawValue
    }

    /// コミットメッセージ。1 行目と trailer
    static func message(kind: SnapshotKind, scope: SnapshotScope, mergeHead: ObjectID?, excluded: [SnapshotExclusion]) -> String {
        var lines = ["Miketa snapshot: \(kind.rawValue)", "", "Miketa-Kind: \(kind.rawValue)", "Miketa-Scope: \(scope.component)"]
        if let mergeHead {
            lines.append("Miketa-Merge-Head: \(mergeHead.hex)")
        }
        for exclusion in excluded {
            switch exclusion.reason {
            case .tooLarge(let size):
                lines.append("Miketa-Excluded: too-large \(size) \(quoted(exclusion.path))")
            case .nestedRepository:
                lines.append("Miketa-Excluded: nested-repository \(quoted(exclusion.path))")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// パスの表記。制御文字、`"`、`\`、UTF-8 でないバイトを含むときだけ、git と同じく `"` で囲んで 8 進でエスケープする
    static func quoted(_ path: RepoPath) -> String {
        let bytes = path.bytes
        let needsQuoting = String(validating: bytes, as: UTF8.self) == nil
            || bytes.contains { $0 < 0x20 || $0 == 0x7F || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") }
        guard needsQuoting else { return path.string }
        var result = "\""
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "\""): result += "\\\""
            case UInt8(ascii: "\\"): result += "\\\\"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x20..<0x7F: result.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                let octal = String(byte, radix: 8)
                result += "\\" + String(repeating: "0", count: 3 - octal.count) + octal
            }
        }
        return result + "\""
    }

    private static func objectID(of output: GitOutput, command: String) throws -> ObjectID {
        let text = String(decoding: output.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = ObjectID(hex: text) else {
            throw GitError.parseFailed(GitParseError(command: command, offset: 0, reason: "object ID expected"))
        }
        return id
    }

    // MARK: - 起動時の掃除

    /// 前の実行が残した一時インデックスを消す。pid のプロセスが動いているもの（このプロセスを含む）は残す
    public func removeStaleTemporaryIndexes() {
        let directory = temporaryDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) else {
            return
        }
        for name in names where name.hasPrefix("index-") {
            let pidText = name.dropFirst("index-".count).prefix { $0 != "-" }
            guard let pid = pid_t(pidText), pid > 0 else { continue }
            if kill(pid, 0) == 0 || errno == EPERM { continue }
            Self.logger.info("Removing a stale temporary index \(name, privacy: .public)")
            try? FileManager.default.removeItem(at: directory.appending(path: name, directoryHint: .notDirectory))
        }
    }
}
