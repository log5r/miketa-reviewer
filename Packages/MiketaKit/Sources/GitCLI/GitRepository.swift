import Foundation
import GitKit
import os
import ProcessKit

/// git コマンドによるリポジトリの読み取り（設計書 5.1、5.2）。
///
/// `open` で検出し、作業ツリーの根を作業ディレクトリにした `GitRepositoryExecutor` で git を実行する。
/// サブフォルダを開いたときは git の上位の探索に任せ、状態と一覧はリポジトリ全体にする（計画 2 の K6）。
public struct GitRepository: GitStatusReading {
    public let location: RepositoryLocation
    public let executor: GitRepositoryExecutor

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "MiketaKit",
        category: "GitCLI.repository"
    )

    /// スナップショットの記録（設計書 5.4。T36）
    public let snapshots: GitSnapshotStore

    public init(
        location: RepositoryLocation,
        executor: GitRepositoryExecutor,
        snapshotConfiguration: GitSnapshotStore.Configuration = .init()
    ) {
        snapshots = GitSnapshotStore(location: location, executor: executor, configuration: snapshotConfiguration)
        self.location = location
        self.executor = executor
    }

    /// `folder` を含むリポジトリを開く。
    ///
    /// - Returns: リポジトリでない、または作業ツリーの中でない（git ディレクトリの中、bare）なら nil
    /// - Throws: `GitError`、`CancellationError`
    public static func open(
        folder: URL,
        git: URL,
        environment: ProcessEnvironment,
        runner: any ProcessRunning = ProcessRunner(),
        configuration: GitRepositoryExecutor.Configuration = .init(),
        snapshotConfiguration: GitSnapshotStore.Configuration = .init()
    ) async throws -> GitRepository? {
        let probe = GitRepositoryExecutor(
            repository: folder,
            git: git,
            environment: environment,
            runner: runner,
            configuration: configuration
        )
        let directories: GitOutput
        do {
            directories = try await probe.run(GitCommand(
                ["rev-parse", "--path-format=absolute", "--git-common-dir", "--absolute-git-dir", "--is-inside-work-tree"],
                access: .read,
                origin: .background
            ))
        } catch let GitError.commandFailed(record)
            where record.exitCode == 128 && record.standardErrorTail.range(of: Data("not a git repository".utf8)) != nil {
            logger.info("The folder is not in a git repository")
            return nil
        }
        let lines = try lines(of: directories.standardOutput, command: "rev-parse", count: 3)
        guard lines[2] == "true" else {
            logger.info("The folder is not in a work tree")
            return nil
        }
        let topLevel = try await probe.run(GitCommand(["rev-parse", "--show-toplevel"], access: .read, origin: .background))
        let workTree = try Self.lines(of: topLevel.standardOutput, command: "rev-parse", count: 1)[0]
        let location = RepositoryLocation(
            workTree: URL(filePath: workTree, directoryHint: .isDirectory),
            gitDirectory: URL(filePath: lines[1], directoryHint: .isDirectory),
            commonGitDirectory: URL(filePath: lines[0], directoryHint: .isDirectory)
        )
        let executor = GitRepositoryExecutor(
            repository: location.workTree,
            git: git,
            environment: environment,
            runner: runner,
            configuration: configuration
        )
        let repository = GitRepository(location: location, executor: executor, snapshotConfiguration: snapshotConfiguration)
        // 起動時の掃除（設計書 5.4）。前の実行が残した一時インデックスを消す
        repository.snapshots.removeStaleTemporaryIndexes()
        return repository
    }

    // MARK: - 状態

    public func status(includeIgnored: Bool) async throws -> RepositoryStatus {
        var arguments = ["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all"]
        if includeIgnored {
            arguments.append("--ignored=matching")
        }
        let output = try await executor.run(GitCommand(arguments, access: .read, origin: .background))
        var status: RepositoryStatus
        do {
            status = try GitParser.status(output.standardOutput)
        } catch {
            throw GitError.parseFailed(error)
        }
        status.inProgressOperation = Self.inProgressOperation(in: location.gitDirectory)
        return status
    }

    /// git ディレクトリのファイルで、進行中の操作を判定する（設計書 5.2）
    static func inProgressOperation(in gitDirectory: URL) -> InProgressOperation? {
        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: gitDirectory.appending(path: name).path(percentEncoded: false))
        }
        if exists("rebase-merge") || (exists("rebase-apply") && !exists("rebase-apply/applying")) {
            return .rebase
        }
        if exists("MERGE_HEAD") {
            return .merge
        }
        if exists("CHERRY_PICK_HEAD") {
            return .cherryPick
        }
        if exists("REVERT_HEAD") {
            return .revert
        }
        // 複数のコミットのチェリーピックで、競合を解いてコミットした後は、sequencer だけが残る
        let todo = gitDirectory.appending(path: "sequencer/todo")
        guard let text = try? String(contentsOf: todo, encoding: .utf8) else { return nil }
        let command = text.split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }?
            .split(separator: " ")
            .first
        switch command {
        case "pick", "p": return .cherryPick
        case "revert": return .revert
        default: return nil
        }
    }

    // MARK: - 内容

    public func readBlob(_ source: BlobSource, path: RepoPath, form: BlobForm) async throws -> Data? {
        var objectName: [UInt8] = switch source {
        case .head: Array("HEAD:".utf8)
        case .index: Array(":".utf8)
        case .revision(let revision): Array("\(revision):".utf8)
        }
        objectName += path.bytes

        switch form {
        case .stored:
            let output = try await executor.run(GitCommand(
                ["cat-file", "--batch", "-z"],
                access: .read,
                origin: .background,
                standardInput: Data(objectName + [0])
            ))
            return try Self.storedContent(of: output.standardOutput, requested: objectName)
        case .workingTree:
            let check = try await executor.run(GitCommand(
                ["cat-file", "--batch-check=%(objectname) %(objecttype)", "-z"],
                access: .read,
                origin: .background,
                standardInput: Data(objectName + [0])
            ))
            guard let (id, type) = try Self.header(of: check.standardOutput, fieldCount: 2), type == "blob" else {
                return nil
            }
            // --filters の見出しの大きさは変換の前の大きさなので、1 つだけ渡して終わりまでを内容とする
            let output = try await executor.run(GitCommand(
                ["cat-file", "--batch", "-z", "--filters"],
                access: .read,
                origin: .background,
                standardInput: Data(Array("\(id.hex) ".utf8) + path.bytes + [0])
            ))
            return try Self.filteredContent(of: output.standardOutput)
        }
    }

    /// `cat-file --batch` の 1 項目。見出しの大きさのとおりに取る。
    ///
    /// 見つからない名前の応答は `<要求した名前> missing` の 1 行で、名前に改行が入りうる。
    /// 内容の末尾と紛れないよう、要求した名前そのものと比べてから見出しを読む
    static func storedContent(of output: Data, requested: [UInt8]) throws -> Data? {
        let bytes = [UInt8](output)
        for suffix in [" missing\n", " ambiguous\n"] where bytes == requested + Array(suffix.utf8) {
            return nil
        }
        guard let newline = bytes.firstIndex(of: 0x0A) else {
            throw GitError.parseFailed(GitParseError(command: "cat-file", offset: 0, reason: "missing header"))
        }
        guard let fields = try header(Array(bytes[..<newline]), fieldCount: 3) else { return nil }
        let (_, type, sizeText) = (fields.0, fields.1, fields.2)
        guard type == "blob" else { return nil }
        let start = newline + 1
        guard let size = Int(sizeText), size >= 0, start + size + 1 == bytes.count, bytes[start + size] == 0x0A else {
            throw GitError.parseFailed(GitParseError(command: "cat-file", offset: start, reason: "content size mismatch"))
        }
        return Data(bytes[start..<(start + size)])
    }

    /// `cat-file --batch --filters` の 1 項目。見出しの行の後から最後の改行の前までを取る
    static func filteredContent(of output: Data) throws -> Data? {
        let bytes = [UInt8](output)
        guard let newline = bytes.firstIndex(of: 0x0A) else {
            throw GitError.parseFailed(GitParseError(command: "cat-file", offset: 0, reason: "missing header"))
        }
        guard let fields = try header(Array(bytes[..<newline]), fieldCount: 3), fields.1 == "blob" else { return nil }
        let start = newline + 1
        guard bytes.count > start, bytes.last == 0x0A else {
            throw GitError.parseFailed(GitParseError(command: "cat-file", offset: start, reason: "missing terminator"))
        }
        return Data(bytes[start..<(bytes.count - 1)])
    }

    /// `--batch-check` の 1 行（`<id> <type>`）。`missing` と `ambiguous` は nil
    static func header(of output: Data, fieldCount: Int) throws -> (ObjectID, String)? {
        let bytes = [UInt8](output)
        guard bytes.last == 0x0A else {
            throw GitError.parseFailed(GitParseError(command: "cat-file", offset: 0, reason: "missing line break"))
        }
        guard let fields = try header(Array(bytes.dropLast()), fieldCount: fieldCount) else { return nil }
        return (fields.0, fields.1)
    }

    /// 見出しの行を分ける。最初の欄がオブジェクト ID でなく、`missing` か `ambiguous` で終わるなら nil
    private static func header(_ line: [UInt8], fieldCount: Int) throws -> (ObjectID, String, String)? {
        let text = String(decoding: line, as: UTF8.self)
        let fields = text.split(separator: " ", omittingEmptySubsequences: false)
        if let id = ObjectID(hex: fields[0]) {
            guard fields.count == fieldCount else {
                throw GitError.parseFailed(GitParseError(command: "cat-file", offset: 0, reason: "unexpected header"))
            }
            return (id, String(fields[1]), fieldCount > 2 ? String(fields[2]) : "")
        }
        // 見つからない名前は、名前（空白を含みうる）の後に missing か ambiguous が付く
        if text.hasSuffix(" missing") || text.hasSuffix(" ambiguous") {
            return nil
        }
        throw GitError.parseFailed(GitParseError(command: "cat-file", offset: 0, reason: "unexpected header"))
    }

    // MARK: - 一覧

    /// 追跡中のファイル（サブモジュールを除く）と、無視されていない未追跡ファイル（ネストしたリポジトリを除く）。
    ///
    /// `ls-files` の素の一覧ではサブモジュールとファイルを区別できず、`--format` は `--others` と併用できないので、
    /// 追跡中（`-s` でモードを読む）と未追跡を分けて読む（設計 5.2）
    public func listFiles() async throws -> [RepoPath] {
        let tracked = try await executor.run(GitCommand(["ls-files", "-s", "-z"], access: .read, origin: .background))
        let untracked = try await executor.run(GitCommand(
            ["ls-files", "-z", "--others", "--exclude-standard"],
            access: .read,
            origin: .background
        ))
        do {
            var seen: Set<RepoPath> = []
            var paths: [RepoPath] = []
            for entry in try GitParser.indexEntries(tracked.standardOutput) where entry.mode != .submodule {
                // 競合中のパスは段ごとに出る
                if seen.insert(entry.path).inserted {
                    paths.append(entry.path)
                }
            }
            for path in try GitParser.paths(untracked.standardOutput) where path.bytes.last != UInt8(ascii: "/") {
                paths.append(path)
            }
            return paths
        } catch {
            throw GitError.parseFailed(error)
        }
    }

    // MARK: - 作業ツリー（T55）

    /// 作業ツリーの根からのパスのファイルを読む（設計書 2.5 の「ワークスペースの外の差分のタブ」）。
    /// パスはバイト列のまま扱う（UTF-8 でない名前も読める）。`..` の要素と絶対パスは作業ツリーの外を指しうるので読まない（nil）。
    /// 途中の要素がシンボリックリンクなら、git と同じくその下のファイルはないものとする（nil。リンク先を読まない）
    @concurrent
    public func readWorkingTreeFile(_ path: RepoPath, maxSize: Int64) async throws -> Data? {
        guard let components = Self.workingTreeComponents(of: path) else { return nil }
        let root = Darwin.open(location.workTree.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw Self.posixError(errno) }
        defer { close(root) }
        return try Self.readFile(components, under: root, maxSize: maxSize)
    }

    /// パスの要素（NUL で終わる）。空、NUL を含む、空の要素、`.`、`..` があれば nil
    static func workingTreeComponents(of path: RepoPath) -> [[CChar]]? {
        let components = path.bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !path.bytes.isEmpty, !path.bytes.contains(0),
              components.allSatisfy({ !$0.isEmpty && !$0.elementsEqual([0x2E]) && !$0.elementsEqual([0x2E, 0x2E]) })
        else { return nil }
        return components.map { ($0 + [0]).map { CChar(bitPattern: $0) } }
    }

    /// `directory` から要素をたどって読む。途中の要素はリンクをたどらずにディレクトリとして開く（リンクか
    /// ディレクトリでなければ、その下はないものとして nil）。最後の要素は、リンクならリンク先のパスの文字列、
    /// 通常のファイルなら内容、ないかほかの種類なら nil
    static func readFile(_ components: [[CChar]], under directory: Int32, maxSize: Int64) throws -> Data? {
        guard let last = components.last else { return nil }
        var parent = directory
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for component in components.dropLast() {
            let fd = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let code = errno
                // ない、ディレクトリでない、シンボリックリンク（O_NOFOLLOW で ELOOP か、O_DIRECTORY で ENOTDIR）
                if code == ENOENT || code == ENOTDIR || code == ELOOP { return nil }
                throw posixError(code)
            }
            opened.append(fd)
            parent = fd
        }

        var info = stat()
        guard fstatat(parent, last, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw posixError(code)
        }
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            var buffer = [UInt8](repeating: 0, count: max(Int(info.st_size), Int(PATH_MAX)) + 1)
            let count = readlinkat(parent, last, &buffer, buffer.count)
            guard count >= 0 else { throw posixError(errno) }
            return Data(buffer[..<count])
        case S_IFREG:
            guard Int64(info.st_size) <= maxSize else { throw CocoaError(.fileReadTooLarge) }
            let fd = openat(parent, last, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw posixError(errno) }
            defer { close(fd) }
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                try Task.checkCancellation()
                let count = read(fd, &chunk, chunk.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError(errno)
                }
                if count == 0 { return data }
                data.append(contentsOf: chunk[..<count])
                // 読んでいる間に伸びたファイルも上限で止める
                guard Int64(data.count) <= maxSize else { throw CocoaError(.fileReadTooLarge) }
            }
        default:
            return nil
        }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    // MARK: - 内部

    /// 改行で終わる行を `count` 個取る
    private static func lines(of output: Data, command: String, count: Int) throws -> [String] {
        let text = String(decoding: output, as: UTF8.self)
        guard text.hasSuffix("\n") else {
            throw GitError.parseFailed(GitParseError(command: command, offset: 0, reason: "missing line break"))
        }
        let lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count == count, lines.allSatisfy({ !$0.isEmpty }) else {
            throw GitError.parseFailed(GitParseError(command: command, offset: 0, reason: "expected \(count) lines"))
        }
        return lines
    }
}

// MARK: - スナップショット（設計書 5.4。T36）

extension GitRepository: SnapshotStore {
    public func record(_ kind: SnapshotKind, scope: SnapshotScope) async throws -> Snapshot {
        try await snapshots.record(kind, scope: scope)
    }

    public func changes(from start: Snapshot, to end: Snapshot) async throws -> [TreeChange] {
        try await snapshots.changes(from: start, to: end)
    }

    public func list(scope: SnapshotScope) async throws -> [Snapshot] {
        try await snapshots.list(scope: scope)
    }
}
