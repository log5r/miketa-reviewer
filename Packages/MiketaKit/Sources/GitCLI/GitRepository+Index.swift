import Darwin
import DiffCore
import Foundation
import GitKit

/// `GitIndexWriting` の実装（設計書 5.3）。パスは引数にせず、標準入力で渡す
extension GitRepository: GitIndexWriting {
    // MARK: - ファイル単位（設計書 5.3 の 4）

    public func stage(_ paths: [RepoPath]) async throws {
        guard !paths.isEmpty else { return }
        _ = try await executor.run(GitCommand(
            ["add", "--all", "--pathspec-from-file=-", "--pathspec-file-nul"],
            access: .write,
            standardInput: Self.nulSeparated(paths)
        ))
    }

    public func unstage(_ paths: [RepoPath]) async throws {
        guard !paths.isEmpty else { return }
        // HEAD がない（最初のコミットの前）と `restore --staged` が失敗するので、インデックスから外す。
        // `-f` は、インデックスの内容が HEAD とも作業ツリーとも違うときに断る検査を外す（`restore --staged` と同じく、
        // ステージした内容を捨てるのがアンステージなので）
        let arguments = try await hasHeadCommit()
            ? ["restore", "--staged", "--pathspec-from-file=-", "--pathspec-file-nul"]
            : ["rm", "--cached", "-f", "--quiet", "--ignore-unmatch", "-r", "--pathspec-from-file=-", "--pathspec-file-nul"]
        _ = try await executor.run(GitCommand(arguments, access: .write, standardInput: Self.nulSeparated(paths)))
    }

    public func discard(_ paths: [RepoPath]) async throws {
        guard !paths.isEmpty else { return }
        // 既定の出どころはインデックス。HEAD がなくても動く
        _ = try await executor.run(GitCommand(
            ["restore", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul"],
            access: .write,
            standardInput: Self.nulSeparated(paths)
        ))
    }

    /// HEAD がコミットを指しているか
    func hasHeadCommit() async throws -> Bool {
        let output = try await executor.run(GitCommand(
            ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
            access: .read,
            acceptedExitCodes: [0, 1]
        ))
        return output.exitCode == 0
    }

    // MARK: - 選択単位（設計書 5.3 の 1〜3）

    public func lineEditingSupport(for path: RepoPath) async throws -> LineEditingSupport {
        if let limitation = try await attributeLimitation(of: path) {
            return .unsupported(limitation)
        }
        let entries = try await indexEntries(at: path)
        if let limitation = Self.entryLimitation(entries) ?? workingTreeLimitation(of: path, hasEntry: !entries.isEmpty) {
            return .unsupported(limitation)
        }
        return .supported
    }

    public func writeIndexEntry(_ entry: IndexEdit.Result, path: RepoPath, expected: ObjectID?) async throws {
        if let limitation = try await attributeLimitation(of: path) {
            throw GitIndexError.lineEditingUnsupported(path, limitation)
        }
        // UTF-8 であることは attributeLimitation で確かめた
        let pathString = path.string
        let workTree = location.workTree
        try await executor.withWriteAccess { scope in
            // 1. blob を書く
            let filters = switch entry.origin {
            case .workingTree: ["--path=\(pathString)"]
            case .repository: ["--no-filters"]
            }
            let hashed = try await scope.run(GitCommand(
                ["hash-object", "-w", "--stdin"] + filters,
                access: .write,
                standardInput: Data(entry.bytes)
            ))
            let text = String(decoding: hashed.standardOutput, as: UTF8.self)
            guard let oid = ObjectID(hex: text.trimmingCharacters(in: .newlines)) else {
                throw GitError.parseFailed(GitParseError(command: "hash-object", offset: 0, reason: "object ID expected"))
            }

            // 2. 書く直前に照合する
            let listed = try await scope.run(GitCommand(["ls-files", "-s", "-z", "--", pathString], access: .read))
            let entries: [IndexEntry]
            do {
                entries = try GitParser.indexEntries(listed.standardOutput).filter { $0.path == path }
            } catch let error as GitParseError {
                throw GitError.parseFailed(error)
            }
            if let limitation = Self.entryLimitation(entries) {
                throw GitIndexError.lineEditingUnsupported(path, limitation)
            }
            guard Self.matches(entries.first?.id, expected: expected) else {
                throw GitIndexError.indexChanged(path)
            }
            let mode: FileMode
            if let current = entries.first {
                mode = current.mode
            } else if let limitation = Self.workingTreeLimitation(of: path, in: workTree, hasEntry: false) {
                throw GitIndexError.lineEditingUnsupported(path, limitation)
            } else {
                mode = Self.newEntryMode(of: path, in: workTree)
            }

            // 3. 登録する
            var record = Data("\(mode) \(oid)\t".utf8)
            record.append(contentsOf: path.bytes)
            record.append(0)
            _ = try await scope.run(GitCommand(["update-index", "-z", "--index-info"], access: .write, standardInput: record))
        }
    }

    public func checkIndexEntry(_ path: RepoPath, expected: ObjectID?) async throws {
        guard path.isValidUTF8 else { throw GitIndexError.lineEditingUnsupported(path, .pathNotUTF8) }
        let listed = try await executor.run(GitCommand(["ls-files", "-s", "-z", "--", path.string], access: .read))
        let entries: [IndexEntry]
        do {
            entries = try GitParser.indexEntries(listed.standardOutput).filter { $0.path == path }
        } catch {
            throw GitError.parseFailed(error)
        }
        if let limitation = Self.entryLimitation(entries) {
            throw GitIndexError.lineEditingUnsupported(path, limitation)
        }
        guard Self.matches(entries.first?.id, expected: expected) else {
            throw GitIndexError.indexChanged(path)
        }
    }

    // MARK: - 判定

    /// filter 属性と、パスの形による制限
    private func attributeLimitation(of path: RepoPath) async throws -> LineEditingLimitation? {
        guard path.isValidUTF8 else { return .pathNotUTF8 }
        var input = Data(path.bytes)
        input.append(0)
        let output = try await executor.run(GitCommand(
            ["check-attr", "-z", "--stdin", "filter"],
            access: .read,
            standardInput: input
        ))
        // <パス> NUL filter NUL <値> NUL
        let fields = output.standardOutput.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count >= 3 else {
            throw GitError.parseFailed(GitParseError(command: "check-attr", offset: 0, reason: "expected 3 fields"))
        }
        let value = String(decoding: fields[2], as: UTF8.self)
        switch value {
        case "unspecified", "unset":
            return nil
        default:
            return .filter(value)
        }
    }

    /// インデックスの項目
    private func indexEntries(at path: RepoPath) async throws -> [IndexEntry] {
        let output = try await executor.run(GitCommand(["ls-files", "-s", "-z", "--", path.string], access: .read))
        do {
            return try GitParser.indexEntries(output.standardOutput).filter { $0.path == path }
        } catch {
            throw GitError.parseFailed(error)
        }
    }

    /// インデックスの項目による制限
    static func entryLimitation(_ entries: [IndexEntry]) -> LineEditingLimitation? {
        if entries.contains(where: { $0.stage != 0 }) { return .conflict }
        switch entries.first?.mode {
        case FileMode.submodule: return .submodule
        case FileMode.symbolicLink: return .symbolicLink
        default: return nil
        }
    }

    private func workingTreeLimitation(of path: RepoPath, hasEntry: Bool) -> LineEditingLimitation? {
        Self.workingTreeLimitation(of: path, in: location.workTree, hasEntry: hasEntry)
    }

    /// インデックスに項目がないパスの、作業ツリーの種類による制限
    static func workingTreeLimitation(of path: RepoPath, in workTree: URL, hasEntry: Bool) -> LineEditingLimitation? {
        guard !hasEntry, let info = lstatInfo(of: path, in: workTree) else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .symbolicLink
        case S_IFDIR: return .submodule
        default: return nil
        }
    }

    /// 新しい項目のモード。作業ツリーのファイルに実行ビットがあれば 100755
    static func newEntryMode(of path: RepoPath, in workTree: URL) -> FileMode {
        guard let info = lstatInfo(of: path, in: workTree) else { return .regular }
        return info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0 ? .executable : .regular
    }

    static func lstatInfo(of path: RepoPath, in workTree: URL) -> stat? {
        var absolute = Array(workTree.path(percentEncoded: false).utf8)
        if absolute.last != UInt8(ascii: "/") { absolute.append(UInt8(ascii: "/")) }
        absolute.append(contentsOf: path.bytes)
        absolute.append(0)
        var info = stat()
        let result = absolute.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { lstat($0.baseAddress!, &info) }
        }
        return result == 0 ? info : nil
    }

    /// 照合。`expected` が nil なら、項目がないか、空の blob の項目（intent-to-add）なら通す（設計書 5.3）
    static func matches(_ actual: ObjectID?, expected: ObjectID?) -> Bool {
        guard let expected else {
            return actual.map(isEmptyBlob) ?? true
        }
        return actual == expected
    }

    /// 空の blob の oid（SHA-1 と SHA-256）
    static func isEmptyBlob(_ id: ObjectID) -> Bool {
        id.hex == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
            || id.hex == "473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813"
    }

    /// NUL で区切ったパスの並び（`--pathspec-file-nul`）
    static func nulSeparated(_ paths: [RepoPath]) -> Data {
        var data = Data()
        for path in paths {
            data.append(contentsOf: path.bytes)
            data.append(0)
        }
        return data
    }
}
