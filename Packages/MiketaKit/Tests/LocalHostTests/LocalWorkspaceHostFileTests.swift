import Darwin
import Foundation
import Testing
import WorkspaceKit
@testable import LocalHost

/// 一覧、読み書き、ファイル操作の結合テスト（一時ディレクトリ）
struct LocalWorkspaceHostFileTests {
    private let nfcName = "\u{304C}.txt"            // が（NFC）
    private let nfdName = "\u{304B}\u{3099}.txt"    // が（NFD）

    // MARK: - ルートとパス

    @Test func normalizesRootAndConvertsPaths() throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        #expect(dir.path.hasPrefix("/var/"))
        #expect(host.rootPath == "/private" + dir.path)
        #expect(host.fileURL(for: path("a/b.txt")).path(percentEncoded: false) == host.rootPath + "/a/b.txt")

        dir.makeDirectory("a")
        dir.write("a/b.txt")
        // リンク経由（/var）の URL も、存在しない項目の URL も、ワークスペースのパスにできる
        #expect(host.workspacePath(for: dir.url.appending(path: "a/b.txt")) == path("a/b.txt"))
        #expect(host.workspacePath(for: dir.url.appending(path: "a/new.txt")) == path("a/new.txt"))
        #expect(host.workspacePath(for: dir.url) == .root)
        #expect(host.workspacePath(for: URL(filePath: "/usr/bin")) == nil)
    }

    // MARK: - 一覧

    @Test func listsAllEntriesWithKinds() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory("sub")
        dir.makeDirectory(".git")
        dir.write("file.txt", "hello")
        dir.write(".gitignore")
        dir.write(".DS_Store")
        symlink("sub", dir.path + "/linkToDir")
        symlink("file.txt", dir.path + "/linkToFile")
        symlink("nowhere", dir.path + "/broken")
        symlink(".", dir.path + "/loop")
        symlink("/usr/bin", dir.path + "/outside")
        mkfifo(dir.path + "/fifo", 0o644)
        let host = try dir.makeHost()

        let entries = try await host.contents(ofDirectory: .root)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        #expect(Set(byName.keys) == ["sub", ".git", "file.txt", ".gitignore", ".DS_Store",
                                     "linkToDir", "linkToFile", "broken", "loop", "outside", "fifo"])
        #expect(byName["sub"]?.kind == .directory)
        #expect(byName[".git"]?.kind == .directory)
        #expect(byName["file.txt"]?.kind == .file)
        #expect(byName["file.txt"]?.stamp?.size == 5)
        #expect(byName["sub"]?.stamp == nil)
        #expect(byName["fifo"]?.kind == .other)
        #expect(byName["linkToDir"]?.kind == .symbolicLink(SymbolicLinkTarget(kind: .directory, pathInWorkspace: path("sub"))))
        #expect(byName["linkToFile"]?.kind == .symbolicLink(SymbolicLinkTarget(kind: .file, pathInWorkspace: path("file.txt"))))
        #expect(byName["broken"]?.kind == .symbolicLink(SymbolicLinkTarget(kind: .unresolved)))
        #expect(byName["loop"]?.kind == .symbolicLink(SymbolicLinkTarget(kind: .directory, pathInWorkspace: .root)))
        #expect(byName["outside"]?.kind == .symbolicLink(SymbolicLinkTarget(kind: .directory, pathInWorkspace: nil)))

        // リンクを通したパスでも一覧できる
        dir.write("sub/inner.txt")
        #expect(try await host.contents(ofDirectory: path("linkToDir")).map(\.path) == [path("linkToDir/inner.txt")])
    }

    @Test func listingReturnsStoredNameForms() async throws {
        let dir = try TemporaryDirectory()
        dir.write(nfcName)
        let host = try dir.makeHost()
        let names = try await host.contents(ofDirectory: .root).map(\.name)
        #expect(names.map(scalars) == [scalars(nfcName)])
    }

    @Test func reportsEntryAndListingErrors() async throws {
        let dir = try TemporaryDirectory()
        dir.write("file.txt")
        let host = try dir.makeHost()
        #expect(try await host.entry(at: path("missing")) == nil)
        #expect(try await host.entry(at: path("file.txt"))?.kind == .file)
        #expect(try await host.entry(at: .root)?.kind == .directory)
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            try await host.contents(ofDirectory: path("missing"))
        }
        await #expect(throws: WorkspaceError.notADirectory(path("file.txt"))) {
            try await host.contents(ofDirectory: path("file.txt"))
        }
    }

    @Test func cancelsListing() async throws {
        let dir = try TemporaryDirectory()
        for index in 0..<1000 { dir.write("f\(index)") }
        let host = try dir.makeHost()
        // キャンセルされた Task から一覧を呼ぶ
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            for await _ in gate {}
            return try await host.contents(ofDirectory: .root)
        }
        task.cancel()
        open.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func walksTreeSkippingNamedDirectoriesAndSymbolicLinks() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory("src")
        dir.makeDirectory("src/deep")
        dir.write("src/deep/a.swift")
        dir.makeDirectory("node_modules")
        dir.write("node_modules/x.js")
        dir.makeDirectory("src/node_modules")
        dir.write("src/node_modules/y.js")
        dir.write(".gitignore")
        symlink("src", dir.path + "/link")
        let host = try dir.makeHost()

        var paths: Set<WorkspacePath> = []
        for try await chunk in host.walk(from: .root, skippingDirectoriesNamed: ["node_modules"]) {
            paths.formUnion(chunk.map(\.path))
        }
        #expect(paths == [path("src"), path("src/deep"), path("src/deep/a.swift"), path("node_modules"),
                          path("src/node_modules"), path(".gitignore"), path("link")])
    }

    @Test func stopsWalkingWhenConsumerStops() async throws {
        let dir = try TemporaryDirectory()
        for index in 0..<3 {
            dir.makeDirectory("d\(index)")
            for file in 0..<800 { dir.write("d\(index)/f\(file)") }
        }
        let host = try dir.makeHost()
        var chunks = 0
        for try await _ in host.walk(from: .root, skippingDirectoriesNamed: []) {
            chunks += 1
            break
        }
        #expect(chunks == 1)
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            for try await _ in host.walk(from: path("missing"), skippingDirectoriesNamed: []) {}
        }
    }

    // MARK: - 読み書き

    @Test func roundTripsContentsWithStamps() async throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        let file = path("note.txt")

        let created = try await host.writeFile(Data("first\r\nline".utf8), to: file, precondition: .absent)
        #expect(dir.contents("note.txt") == "first\r\nline")
        let read = try await host.readFile(at: file, maxSize: 1 << 20)
        #expect(read.data == Data("first\r\nline".utf8))
        #expect(read.stamp == created)
        #expect(try await host.stamp(at: file) == created)
        #expect(created == diskStamp(dir.path + "/note.txt"))

        let replaced = try await host.writeFile(Data("second".utf8), to: file, precondition: .unchanged(created))
        #expect(dir.contents("note.txt") == "second")
        #expect(replaced == diskStamp(dir.path + "/note.txt"))
        #expect(replaced.size == 6)

        // 一時ファイルが残らない
        #expect(dir.storedNames() == ["note.txt"])
    }

    @Test func enforcesWritePreconditions() async throws {
        let dir = try TemporaryDirectory()
        dir.write("a.txt", "old")
        let host = try dir.makeHost()
        let stamp = try #require(try await host.stamp(at: path("a.txt")))

        await #expect(throws: WorkspaceError.itemExists(path("a.txt"))) {
            try await host.writeFile(Data(), to: path("a.txt"), precondition: .absent)
        }
        // 外部で書き換えられた
        try runShell("printf 'changed by others' > a.txt", in: dir.path)
        await #expect(throws: WorkspaceError.modifiedOnDisk(path("a.txt"))) {
            try await host.writeFile(Data("mine".utf8), to: path("a.txt"), precondition: .unchanged(stamp))
        }
        #expect(dir.contents("a.txt") == "changed by others")
        await #expect(throws: WorkspaceError.itemNotFound(path("gone.txt"))) {
            try await host.writeFile(Data(), to: path("gone.txt"), precondition: .unchanged(stamp))
        }
        _ = try await host.writeFile(Data("mine".utf8), to: path("a.txt"), precondition: .none)
        #expect(dir.contents("a.txt") == "mine")
        #expect(dir.storedNames().sorted() == ["a.txt"])
    }

    @Test func reportsReadErrors() async throws {
        let dir = try TemporaryDirectory()
        dir.write("big.txt", String(repeating: "x", count: 100))
        dir.makeDirectory("sub")
        let host = try dir.makeHost()
        await #expect(throws: WorkspaceError.fileTooLarge(path("big.txt"), size: 100)) {
            try await host.readFile(at: path("big.txt"), maxSize: 99)
        }
        #expect(try await host.readFile(at: path("big.txt"), maxSize: 100).data.count == 100)
        await #expect(throws: WorkspaceError.notARegularFile(path("sub"))) {
            try await host.readFile(at: path("sub"), maxSize: 100)
        }
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            try await host.readFile(at: path("missing"), maxSize: 100)
        }
        #expect(try await host.stamp(at: path("missing")) == nil)
        await #expect(throws: WorkspaceError.itemNotFound(path("nodir/new.txt"))) {
            try await host.writeFile(Data(), to: path("nodir/new.txt"), precondition: .absent)
        }
    }

    /// 最初の `fstat` より後にファイルが伸びても、上限を超えた時点で読むのをやめる
    @Test func stopsReadingWhenFileGrowsPastLimit() throws {
        let dir = try TemporaryDirectory()
        let size = 3 << 20
        dir.write("growing.log", String(repeating: "x", count: size))
        let host = try dir.makeHost()
        let fd = open(dir.path + "/growing.log", O_RDONLY)
        #expect(fd >= 0)
        defer { close(fd) }

        // 最初の fstat で空だったファイルが、読む前に 3 MiB まで伸びた場合を、期待サイズ 0 で再現する
        #expect(throws: WorkspaceError.fileTooLarge(path("growing.log"), size: Int64(size))) {
            try host.readAll(fd, expectedSize: 0, maxSize: 1 << 20, path: path("growing.log"))
        }
        // 末尾まで読まずにやめている（1 MiB ずつ読むので、2 MiB 読んだところで超える）
        #expect(lseek(fd, 0, SEEK_CUR) == 2 << 20)
        #expect(try host.readAll(fd, expectedSize: size, maxSize: Int64(size), path: path("growing.log")).count == size)
    }

    @Test func writesThroughSymbolicLinkKeepingTheLink() async throws {
        let dir = try TemporaryDirectory()
        dir.write("target.txt", "old")
        symlink("target.txt", dir.path + "/link.txt")
        let host = try dir.makeHost()

        let stamp = try await host.writeFile(Data("new".utf8), to: path("link.txt"), precondition: .none)
        #expect(dir.contents("target.txt") == "new")
        #expect(try await host.entry(at: path("link.txt"))?.kind == .symbolicLink(SymbolicLinkTarget(kind: .file, pathInWorkspace: path("target.txt"))))
        #expect(stamp == diskStamp(dir.path + "/target.txt"))
    }

    /// リンク先のパスの文字列を、リンクをたどらずに読む（T43。差分の作業ツリー側）。壊れたリンクも読める
    @Test func readsSymbolicLinkTargets() async throws {
        let dir = try TemporaryDirectory()
        dir.write("target.txt", "contents")
        symlink("target.txt", dir.path + "/link.txt")
        symlink("../nowhere/\u{304C}", dir.path + "/broken")
        let host = try dir.makeHost()

        #expect(try await host.readSymbolicLink(at: path("link.txt")) == Data("target.txt".utf8))
        #expect(try await host.readSymbolicLink(at: path("broken")) == Data("../nowhere/\u{304C}".utf8))
        #expect(try await host.readSymbolicLink(at: path("target.txt")) == nil)
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            try await host.readSymbolicLink(at: path("missing"))
        }
    }

    /// 修正 2: 拡張属性、ACL、アクセス権を引き継ぎ、スタンプは書いた内容のもの
    @Test(arguments: allLocations)
    func preservesExtendedAttributesAndACLOnAtomicWrite(location: LocalWorkspaceHost.TemporaryLocation) async throws {
        let dir = try TemporaryDirectory()
        dir.write("tagged.txt", "old")
        let file = dir.path + "/tagged.txt"
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0)
        let attributes: [(String, Data)] = [
            ("com.apple.metadata:_kMDItemUserTags", tags),
            ("com.apple.quarantine", Data("0083;00000000;Safari;".utf8)),
            ("user.custom", Data("value".utf8)),
        ]
        for (name, value) in attributes {
            #expect(value.withUnsafeBytes { setxattr(file, name, $0.baseAddress, $0.count, 0, 0) } == 0)
        }
        try runShell("chmod +a 'everyone allow readattr' tagged.txt", in: dir.path)
        chmod(file, 0o640)
        // 元の更新時刻を過去にしておき、更新時刻が写されないことを確かめる
        var times = [timespec(tv_sec: 1_000_000_000, tv_nsec: 0), timespec(tv_sec: 1_000_000_000, tv_nsec: 0)]
        utimensat(AT_FDCWD, file, &times, 0)
        // 書く前に読んだ値と比べる（quarantine を含め、値が変わらないこと）
        let originals = attributes.map { extendedAttribute(file, $0.0) }
        #expect(originals.allSatisfy { $0 != nil })
        let host = try dir.makeHost()
        let before = try #require(try await host.stamp(at: path("tagged.txt")))

        let stamp = try host.writeFile(Data("new contents".utf8), to: path("tagged.txt"), precondition: .unchanged(before), temporaryLocation: location)
        #expect(dir.storedNames() == ["tagged.txt"])

        for ((name, _), original) in zip(attributes, originals) {
            #expect(extendedAttribute(file, name) == original, "拡張属性 \(name)")
        }
        #expect(aclText(file)?.contains("readattr") == true)
        var info = stat()
        stat(file, &info)
        #expect(info.st_mode & 0o777 == 0o640)
        #expect(stamp == diskStamp(file))
        #expect(stamp.size == 12)
        #expect(stamp.modificationSeconds > 1_000_000_000)
        #expect(try await host.readFile(at: path("tagged.txt"), maxSize: 100).stamp == stamp)
    }

    // MARK: - 一時ファイルの場所

    /// 置き換え用ディレクトリは、置き換え先と同じボリュームにでき、ワークスペースの外にある
    @Test func replacementDirectoryIsOnSameVolumeOutsideWorkspace() throws {
        let dir = try TemporaryDirectory()
        dir.write("a.txt")
        let host = try dir.makeHost()
        let target = host.rootPath + "/a.txt"
        let replacement = try #require(LocalWorkspaceHost.makeReplacementDirectory(for: target))
        defer { LocalWorkspaceHost.removeReplacementDirectory(replacement) }
        var targetInfo = stat(), replacementInfo = stat()
        stat(target, &targetInfo)
        stat(replacement, &replacementInfo)
        #expect(targetInfo.st_dev == replacementInfo.st_dev)
        #expect(!(LocalWorkspaceHost.realPath(replacement) ?? replacement).hasPrefix(host.rootPath + "/"))
        // 置き換え先がまだないとき（新規ファイル）も得られる
        let forNew = try #require(LocalWorkspaceHost.makeReplacementDirectory(for: host.rootPath + "/new.txt"))
        LocalWorkspaceHost.removeReplacementDirectory(forNew)
        #expect(!FileManager.default.fileExists(atPath: forNew))
    }

    /// 書き込みの後に置き換え用ディレクトリが残らない。ワークスペースにも一時ファイルが残らない
    @Test(arguments: allLocations)
    func leavesNoTemporaryItems(location: LocalWorkspaceHost.TemporaryLocation) async throws {
        let dir = try TemporaryDirectory()
        dir.write("existing.txt", "old")
        let host = try dir.makeHost()
        let before = replacementDirectories()

        _ = try host.writeFile(Data("new".utf8), to: path("existing.txt"), precondition: .none, temporaryLocation: location)
        _ = try host.writeFile(Data("created".utf8), to: path("created.txt"), precondition: .absent, temporaryLocation: location)
        #expect(throws: WorkspaceError.itemExists(path("created.txt"))) {
            try host.writeFile(Data(), to: path("created.txt"), precondition: .absent, temporaryLocation: location)
        }
        #expect(throws: WorkspaceError.modifiedOnDisk(path("existing.txt"))) {
            try host.writeFile(Data(), to: path("existing.txt"), precondition: .unchanged(FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 0)), temporaryLocation: location)
        }

        #expect(dir.storedNames().sorted() == ["created.txt", "existing.txt"])
        #expect(dir.contents("existing.txt") == "new")
        // 並行するほかのテストの置き換え用ディレクトリは一時的にあるだけなので、消えるのを待つ
        #expect(try await eventually(timeout: .seconds(5)) { replacementDirectories().isSubset(of: before) })
    }

    /// `.absent` は排他的で、同時に作ろうとしても 1 つだけが成功する
    @Test(arguments: allLocations)
    func absentWriteIsExclusive(location: LocalWorkspaceHost.TemporaryLocation) async throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        let results = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<16 {
                group.addTask {
                    do {
                        _ = try host.writeFile(Data("\(index)".utf8), to: path("race.txt"), precondition: .absent, temporaryLocation: location)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(results.filter { $0 }.count == 1)
        #expect(dir.storedNames() == ["race.txt"])
    }

    // MARK: - 名前の形（修正 1）

    /// ホストが新しく作る名前は、どの操作でも fileSystemRepresentation（NFD）の形になる
    @Test(arguments: allLocations)
    func createsNewNamesInFileSystemRepresentation(location: LocalWorkspaceHost.TemporaryLocation) async throws {
        let dir = try TemporaryDirectory()
        dir.write("source.txt", "s")
        let host = try dir.makeHost()
        let expected = scalars(nfdName)

        _ = try host.writeFile(Data("w".utf8), to: path("w-" + nfcName), precondition: .absent, temporaryLocation: location)
        _ = try host.writeFile(Data("n".utf8), to: path("n-" + nfcName), precondition: .none, temporaryLocation: location)
        try await host.createDirectory(at: path("d-" + nfcName))
        try await host.copyItem(at: path("source.txt"), to: path("c-" + nfcName))
        dir.write("moving.txt")
        _ = try await host.moveItem(at: path("moving.txt"), to: path("m-" + nfcName))

        let stored = dir.storedNames().filter { $0.unicodeScalars.contains { $0.value > 0x7f } }
        #expect(stored.count == 5)
        for name in stored {
            #expect(Array(scalars(name).dropFirst(2)) == expected, "\(name.prefix(1)) の形")
        }
    }

    /// 既存のファイルを置き換えても、保存されていた名前の形は変わらない
    @Test(arguments: allLocations)
    func atomicReplacementKeepsStoredNameForm(location: LocalWorkspaceHost.TemporaryLocation) async throws {
        let dir = try TemporaryDirectory()
        dir.write(nfcName, "old")   // POSIX なので NFC のまま保存される
        let host = try dir.makeHost()
        #expect(dir.storedNames().map(scalars) == [scalars(nfcName)])

        _ = try host.writeFile(Data("by NFD path".utf8), to: path(nfdName), precondition: .none, temporaryLocation: location)
        #expect(dir.storedNames().map(scalars) == [scalars(nfcName)])
        _ = try host.writeFile(Data("by NFC path".utf8), to: path(nfcName), precondition: .none, temporaryLocation: location)
        #expect(dir.storedNames().map(scalars) == [scalars(nfcName)])
        #expect(dir.contents(nfcName) == "by NFC path")
    }

    // MARK: - ファイル操作

    @Test func movesAndRenamesItems() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory("dir")
        dir.write("dir/a.txt", "a")
        dir.makeDirectory("target")
        dir.write("other.txt")
        let host = try dir.makeHost()

        let move = try await host.moveItem(at: path("dir"), to: path("target/renamed"))
        #expect(move == PathMove(source: path("dir"), destination: path("target/renamed")))
        #expect(dir.contents("target/renamed/a.txt") == "a")
        #expect(!dir.exists("dir"))
        #expect(move.relocated(path("dir/a.txt")) == path("target/renamed/a.txt"))

        await #expect(throws: WorkspaceError.itemExists(path("target/renamed"))) {
            try await host.moveItem(at: path("other.txt"), to: path("target/renamed"))
        }
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            try await host.moveItem(at: path("missing"), to: path("new"))
        }
        #expect(dir.exists("other.txt"))
    }

    @Test func renamesOnlyTheCase() async throws {
        let dir = try TemporaryDirectory()
        dir.write("readme.md", "r")
        dir.write("other.md")
        let host = try dir.makeHost()
        let caseSensitive = try await host.namesAreCaseSensitive(in: .root)

        _ = try await host.moveItem(at: path("readme.md"), to: path("README.md"))
        #expect(dir.storedNames().sorted() == ["README.md", "other.md"])
        if !caseSensitive {
            // 大文字小文字を区別しないボリュームでは、別の項目の大文字小文字違いの名前は既にあるものとして扱う
            await #expect(throws: WorkspaceError.itemExists(path("Readme.md"))) {
                try await host.moveItem(at: path("other.md"), to: path("Readme.md"))
            }
        }
    }

    @Test func copiesItems() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory("dir")
        dir.write("dir/a.txt", "a")
        let host = try dir.makeHost()

        try await host.copyItem(at: path("dir"), to: path("dir copy"))
        #expect(dir.contents("dir copy/a.txt") == "a")
        #expect(dir.contents("dir/a.txt") == "a")
        await #expect(throws: WorkspaceError.itemExists(path("dir copy"))) {
            try await host.copyItem(at: path("dir/a.txt"), to: path("dir copy"))
        }
    }

    @Test func createsDirectories() async throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        try await host.createDirectory(at: path("new"))
        #expect(try await host.entry(at: path("new"))?.kind == .directory)
        await #expect(throws: WorkspaceError.itemExists(path("new"))) {
            try await host.createDirectory(at: path("new"))
        }
    }

    @Test func movesItemsToTrash() async throws {
        let dir = try TemporaryDirectory()
        let name = "trash-test-\(UUID().uuidString).txt"
        dir.write(name, "t")
        let host = try dir.makeHost()

        let trashed = try await host.moveToTrash(at: path(name))
        #expect(!dir.exists(name))
        #expect(FileManager.default.fileExists(atPath: trashed.path(percentEncoded: false)))
        #expect(FileManager.default.contents(atPath: trashed.path(percentEncoded: false)) == Data("t".utf8))
        // 後片付け: ゴミ箱に実際に入った項目（返った URL）だけを消す
        try removeFromTrash(trashed)

        // プロトコルの入口（移動先を返さない）は、失敗の経路で確かめる
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            try await host.trashItem(at: path("missing"))
        }
    }

    // MARK: - FSEvents のフラグの変換

    @Test func translatesEventFlags() {
        func scope(_ flags: Int...) -> ChangeScope? {
            FSEventTranslation.scope(for: FSEventStreamEventFlags(flags.reduce(0, |)))
        }
        #expect(scope(kFSEventStreamEventFlagItemCreated, kFSEventStreamEventFlagItemIsFile) == .item)
        #expect(scope(kFSEventStreamEventFlagItemRenamed, kFSEventStreamEventFlagItemIsFile) == .item)
        #expect(scope(kFSEventStreamEventFlagItemModified, kFSEventStreamEventFlagItemIsDir) == .item)
        #expect(scope(kFSEventStreamEventFlagItemRenamed, kFSEventStreamEventFlagItemIsDir) == .subtree)
        #expect(scope(kFSEventStreamEventFlagItemRemoved, kFSEventStreamEventFlagItemIsDir) == .subtree)
        #expect(scope(kFSEventStreamEventFlagItemCreated, kFSEventStreamEventFlagItemIsDir) == .subtree)
        #expect(scope(kFSEventStreamEventFlagMustScanSubDirs) == .subtree)
        #expect(scope(kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped) == .subtree)
        #expect(scope(kFSEventStreamEventFlagRootChanged) == .subtree)
        #expect(scope(kFSEventStreamEventFlagEventIdsWrapped) == nil)
        #expect(scope(kFSEventStreamEventFlagHistoryDone) == nil)

        let root = "/private/var/root"
        let events = FSEventTranslation.events(
            paths: [root + "/a.txt", root, "/elsewhere/x", root + "/dir"],
            flags: [
                FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile),
                FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged),
                FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile),
                FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsDir),
            ]
        ) { absolute in
            absolute == root ? .root : absolute.hasPrefix(root + "/") ? WorkspacePath(String(absolute.dropFirst(root.count + 1))) : nil
        }
        #expect(events == [
            FileSystemEvent(path: path("a.txt"), scope: .item),
            FileSystemEvent(path: .root, scope: .subtree),
            FileSystemEvent(path: path("dir"), scope: .subtree),
        ])
    }

    /// 通知の欠落はパスが "/" で届くことがあり（FSEvents.h）、配下の見直しはルートの祖先で届くことがある。
    /// どちらも捨てずにルートの見直しにする
    @Test func dropsAndScansOutsideRootBecomeRootRescan() {
        let root = "/private/var/root"
        let mustScan = kFSEventStreamEventFlagMustScanSubDirs
        let events = FSEventTranslation.events(
            paths: ["/", "/", root + "/sub", "/private/var", "/elsewhere/x"],
            flags: [
                FSEventStreamEventFlags(mustScan | kFSEventStreamEventFlagUserDropped),
                FSEventStreamEventFlags(mustScan | kFSEventStreamEventFlagKernelDropped),
                FSEventStreamEventFlags(mustScan | kFSEventStreamEventFlagUserDropped),
                FSEventStreamEventFlags(mustScan),
                FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir),
            ]
        ) { absolute in
            absolute == root ? .root : absolute.hasPrefix(root + "/") ? WorkspacePath(String(absolute.dropFirst(root.count + 1))) : nil
        }
        #expect(events == [
            FileSystemEvent(path: .root, scope: .subtree),
            FileSystemEvent(path: .root, scope: .subtree),
            FileSystemEvent(path: .root, scope: .subtree),
            FileSystemEvent(path: .root, scope: .subtree),
        ])
    }
}

// MARK: - 補助

private let allLocations: [LocalWorkspaceHost.TemporaryLocation] = [.replacementDirectory, .sameDirectory]

/// `$TMPDIR/TemporaryItems` の下の置き換え用ディレクトリ
private func replacementDirectories() -> Set<String> {
    let parent = NSTemporaryDirectory() + "TemporaryItems"
    let names = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
    return Set(names.filter { $0.hasPrefix("NSIRD_") })
}

private func diskStamp(_ absolute: String) -> FileStamp {
    var info = stat()
    stat(absolute, &info)
    return FileStamp(
        modificationSeconds: Int64(info.st_mtimespec.tv_sec),
        modificationNanoseconds: Int32(info.st_mtimespec.tv_nsec),
        size: Int64(info.st_size)
    )
}

private func extendedAttribute(_ file: String, _ name: String) -> Data? {
    let size = getxattr(file, name, nil, 0, 0, 0)
    guard size >= 0 else { return nil }
    var data = Data(count: size)
    let read = data.withUnsafeMutableBytes { getxattr(file, name, $0.baseAddress, size, 0, 0) }
    return read == size ? data : nil
}

private func aclText(_ file: String) -> String? {
    guard let acl = acl_get_file(file, ACL_TYPE_EXTENDED) else { return nil }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard let text = acl_to_text(acl, nil) else { return nil }
    defer { acl_free(text) }
    return String(cString: text)
}
