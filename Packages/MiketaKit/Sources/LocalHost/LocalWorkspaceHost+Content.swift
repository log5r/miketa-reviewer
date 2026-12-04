import Darwin
import Foundation
import WorkspaceKit

/// `FileContentAccessing` の実装
extension LocalWorkspaceHost {
    /// 読み込みの間に変わり続けたときに読み直す回数
    static let readAttempts = 3

    @concurrent
    public func readFile(at path: WorkspacePath, maxSize: Int64) async throws -> FileContents {
        let fd = open(absolutePath(path), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXSupport.error(errno, path: path) }
        defer { close(fd) }

        for _ in 0..<Self.readAttempts {
            try Task.checkCancellation()
            let before = try fileStatus(fd, path: path)
            guard POSIXSupport.isRegularFile(before) else { throw WorkspaceError.notARegularFile(path) }
            guard Int64(before.st_size) <= maxSize else {
                throw WorkspaceError.fileTooLarge(path, size: Int64(before.st_size))
            }
            let data = try readAll(fd, expectedSize: Int(before.st_size), maxSize: maxSize, path: path)
            let after = try fileStatus(fd, path: path)
            let stamp = POSIXSupport.stamp(of: after)
            // 同じファイル記述子の 2 回の fstat が一致し、読んだ量がサイズと一致すれば、内容とスタンプは同じ時点のもの
            if POSIXSupport.stamp(of: before) == stamp, Int64(data.count) == stamp.size {
                return FileContents(data: data, stamp: stamp)
            }
        }
        throw WorkspaceError.modifiedOnDisk(path)
    }

    @concurrent
    public func readSymbolicLink(at path: WorkspacePath) async throws -> Data? {
        let absolute = absolutePath(path)
        guard let info = try POSIXSupport.lstatOrNil(absolute, path: path) else { throw WorkspaceError.itemNotFound(path) }
        guard POSIXSupport.isSymbolicLink(info) else { return nil }
        var buffer = [UInt8](repeating: 0, count: max(Int(info.st_size), Int(PATH_MAX)) + 1)
        let count = readlink(absolute, &buffer, buffer.count)
        guard count >= 0 else { throw POSIXSupport.error(errno, path: path) }
        return Data(buffer[..<count])
    }

    @concurrent
    public func writeFile(_ data: Data, to path: WorkspacePath, precondition: WritePrecondition) async throws -> FileStamp {
        try writeFile(data, to: path, precondition: precondition, temporaryLocation: .replacementDirectory)
    }

    /// 一時ファイルを置く場所（設計 3.5）
    enum TemporaryLocation {
        /// 置き換え先と同じボリュームの置き換え用ディレクトリ（ワークスペースの外）。作れなければ `.sameDirectory` に退避する
        case replacementDirectory
        /// 置き換え先と同じディレクトリ（退避の経路）
        case sameDirectory
    }

    /// 書き込みの本体。退避の経路をテストできるように、一時ファイルの場所を選べる
    func writeFile(
        _ data: Data,
        to path: WorkspacePath,
        precondition: WritePrecondition,
        temporaryLocation: TemporaryLocation
    ) throws -> FileStamp {
        guard !path.isRoot else { throw WorkspaceError.notARegularFile(path) }
        try Task.checkCancellation()

        // 置き換え先を決める。リンクならリンク先に書き、リンクは残す
        let given = absolutePath(path)
        var target = given
        var original: stat?
        if let linkInfo = try POSIXSupport.lstatOrNil(given, path: path) {
            if POSIXSupport.isSymbolicLink(linkInfo) {
                guard let resolved = Self.realPath(given) else {
                    // 壊れたリンク。リンク先を作ることはしない
                    throw WorkspaceError.itemNotFound(path)
                }
                target = resolved
                original = try POSIXSupport.statOrNil(resolved, path: path)
            } else {
                original = linkInfo
            }
        } else {
            target = absolutePathForNewItem(path)
        }
        if let original, !POSIXSupport.isRegularFile(original) {
            throw WorkspaceError.notARegularFile(path)
        }
        try check(precondition, current: original, path: path)

        // 一時ファイルの場所を決める
        let targetName = (target as NSString).lastPathComponent
        let targetDirectory = (target as NSString).deletingLastPathComponent
        var replacementDirectory: String?
        if temporaryLocation == .replacementDirectory {
            replacementDirectory = Self.makeReplacementDirectory(for: target)
        }
        defer {
            if let replacementDirectory { Self.removeReplacementDirectory(replacementDirectory) }
        }
        let temporary =
            if let replacementDirectory { replacementDirectory + "/" + targetName }
            else { targetDirectory + "/." + targetName + ".miketa-" + UUID().uuidString + ".tmp" }

        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw POSIXSupport.error(errno, path: path) }
        var removesTemporary = true
        defer {
            if removesTemporary { unlink(temporary) }
        }
        let stamp: FileStamp
        do {
            defer { close(fd) }
            try writeAll(fd, data: data, path: path)
            if let original {
                try inheritMetadata(from: target, mode: original.st_mode, to: fd, path: path)
            }
            guard fsync(fd) == 0 else { throw POSIXSupport.error(errno, path: path) }
            // 拡張属性と ACL の写しと fchmod は更新時刻を変えない。rename(2) も更新時刻、サイズ、inode を変えない（設計 3.5）
            stamp = POSIXSupport.stamp(of: try fileStatus(fd, path: path))
        }

        // 置き換える直前に前提を確かめ直す
        try check(precondition, current: try POSIXSupport.statOrNil(target, path: path), path: path)
        try Task.checkCancellation()
        let result: Int32 =
            if precondition == .absent { renamex_np(temporary, target, UInt32(RENAME_EXCL)) }
            else { rename(temporary, target) }
        guard result == 0 else {
            let code = errno
            if code == EXDEV, replacementDirectory != nil {
                // 置き換え用ディレクトリが別のボリュームだった。同じディレクトリの一時ファイルでやり直す
                Self.logger.info("置き換え用ディレクトリが別のボリュームだったので退避する: \(path.description)")
                // ここの一時ファイルと置き換え用ディレクトリは、戻るときに消える
                return try writeFile(data, to: path, precondition: precondition, temporaryLocation: .sameDirectory)
            }
            throw POSIXSupport.error(code, path: path)
        }
        removesTemporary = false
        return stamp
    }

    /// 置き換え先と同じボリュームの置き換え用ディレクトリを作る。作れなければ nil
    static func makeReplacementDirectory(for target: String) -> String? {
        do {
            let url = try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: URL(filePath: target),
                create: true
            )
            return url.path(percentEncoded: false)
        } catch {
            logger.info("置き換え用ディレクトリを作れなかったので、同じディレクトリに一時ファイルを置く: \(String(describing: error))")
            return nil
        }
    }

    static func removeReplacementDirectory(_ directory: String) {
        if rmdir(directory) != 0 {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }

    @concurrent
    public func stamp(at path: WorkspacePath) async throws -> FileStamp? {
        guard let info = try POSIXSupport.statOrNil(absolutePath(path), path: path) else { return nil }
        guard POSIXSupport.isRegularFile(info) else { throw WorkspaceError.notARegularFile(path) }
        return POSIXSupport.stamp(of: info)
    }

    // MARK: - 実装

    private func check(_ precondition: WritePrecondition, current: stat?, path: WorkspacePath) throws {
        switch precondition {
        case .none:
            break
        case .absent:
            if current != nil { throw WorkspaceError.itemExists(path) }
        case .unchanged(let expected):
            guard let current else { throw WorkspaceError.itemNotFound(path) }
            if POSIXSupport.stamp(of: current) != expected { throw WorkspaceError.modifiedOnDisk(path) }
        }
    }

    /// 元のファイルの拡張属性（Finder のタグ、quarantine など）と ACL、アクセス権を一時ファイルに写す。
    /// COPYFILE_STAT は更新時刻も写すので使わない
    private func inheritMetadata(from original: String, mode: mode_t, to fd: Int32, path: WorkspacePath) throws {
        let source = open(original, O_RDONLY | O_CLOEXEC)
        if source >= 0 {
            defer { close(source) }
            if fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) != 0 {
                Self.logger.error("拡張属性と ACL を引き継げなかった: \(path.description), errno \(errno)")
            }
            // fcopyfile は quarantine を付け直し、時刻を書き換えてエージェント名を落とす（実機）。元の値をそのまま写す
            copyRawAttribute(Self.quarantineAttribute, from: source, to: fd)
        } else {
            Self.logger.error("拡張属性と ACL を引き継ぐために元のファイルを開けなかった: \(path.description), errno \(errno)")
        }
        guard fchmod(fd, mode & 0o7777) == 0 else { throw POSIXSupport.error(errno, path: path) }
    }

    static let quarantineAttribute = "com.apple.quarantine"

    /// 拡張属性を 1 つ、値を変えずに写す。元になければ何もしない
    private func copyRawAttribute(_ name: String, from source: Int32, to destination: Int32) {
        let size = fgetxattr(source, name, nil, 0, 0, 0)
        guard size > 0 else { return }
        var value = [UInt8](repeating: 0, count: size)
        let read = value.withUnsafeMutableBytes { fgetxattr(source, name, $0.baseAddress, size, 0, 0) }
        guard read == size else { return }
        _ = value.withUnsafeBytes { fsetxattr(destination, name, $0.baseAddress, size, 0, 0) }
    }

    private func fileStatus(_ fd: Int32, path: WorkspacePath) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXSupport.error(errno, path: path) }
        return info
    }

    /// 先頭から末尾まで読む。読んでいる間に伸びて `maxSize` を超えたら、その時点でやめて `fileTooLarge` を投げる
    func readAll(_ fd: Int32, expectedSize: Int, maxSize: Int64, path: WorkspacePath) throws -> Data {
        guard lseek(fd, 0, SEEK_SET) == 0 else { throw POSIXSupport.error(errno, path: path) }
        var data = Data(capacity: expectedSize)
        let chunkSize = 1 << 20
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, chunkSize) }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXSupport.error(errno, path: path)
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            if Int64(data.count) > maxSize {
                let current = (try? fileStatus(fd, path: path)).map { Int64($0.st_size) } ?? 0
                throw WorkspaceError.fileTooLarge(path, size: max(Int64(data.count), current))
            }
            if data.count % (16 << 20) < chunkSize { try Task.checkCancellation() }
        }
        return data
    }

    private func writeAll(_ fd: Int32, data: Data, path: WorkspacePath) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXSupport.error(errno, path: path)
                }
                offset += count
            }
        }
    }
}
