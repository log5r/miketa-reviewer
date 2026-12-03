import Foundation
import LocalHost
import Testing
import WorkspaceKit

/// ファイル操作の入口（`WorkspaceSession`。T14）を、一時ディレクトリの `LocalWorkspaceHost` で動かし、
/// 結果がディスクに反映されることを確かめる（仕様 FT-02）。セッションは始めない（監視しない）。
@MainActor
struct FileOperationLocalTests {
    private func makeSession(_ dir: TemporaryDirectory) throws -> WorkspaceSession {
        let host = try dir.makeHost()
        // 文書は開かないので、テキスト文書は作らない
        return WorkspaceSession(rootURL: host.rootURL, host: host) { _, _ in
            preconditionFailure("このテストは文書を開かない")
        }
    }

    @Test func createsRenamesAndDuplicatesOnDisk() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory("src")
        dir.write("src/a.txt", "a")
        let session = try makeSession(dir)

        let file = try await session.createFile(preferredName: "untitled file", in: path("src"))
        let second = try await session.createFile(preferredName: "untitled file", in: path("src"))
        let folder = try await session.createDirectory(preferredName: "untitled folder", in: .root)
        #expect(file == path("src/untitled file"))
        #expect(second == path("src/untitled file 2"))
        #expect(dir.contents("src/untitled file") == "")
        #expect(try await session.host.entry(at: folder)?.kind == .directory)

        let move = try await session.renameItem(at: path("src/a.txt"), to: "b.txt")
        #expect(move == PathMove(source: path("src/a.txt"), destination: path("src/b.txt")))
        #expect(!dir.exists("src/a.txt"))
        #expect(dir.contents("src/b.txt") == "a")

        let copy = try await session.duplicateItem(at: path("src/b.txt"), copyWord: "copy")
        let folderCopy = try await session.duplicateItem(at: path("src"), copyWord: "copy")
        #expect(copy == path("src/b copy.txt"))
        #expect(dir.contents("src/b copy.txt") == "a")
        #expect(folderCopy == path("src copy"))
        #expect(dir.contents("src copy/b.txt") == "a")
        #expect(dir.contents("src/b.txt") == "a")
    }

    /// 大文字小文字だけの名前変更（このボリュームが区別しなくてもできる）と、ほかの項目との大文字小文字違いの衝突
    @Test func renamesOnlyTheCaseThroughTheSession() async throws {
        let dir = try TemporaryDirectory()
        dir.write("readme.md", "r")
        dir.write("other.md")
        let session = try makeSession(dir)
        let caseSensitive = try await session.host.namesAreCaseSensitive(in: .root)

        _ = try await session.renameItem(at: path("readme.md"), to: "README.md")
        #expect(dir.storedNames().sorted() == ["README.md", "other.md"])
        if !caseSensitive {
            await #expect(throws: WorkspaceError.invalidName(.alreadyExists("README.md"))) {
                try await session.renameItem(at: path("other.md"), to: "Readme.md")
            }
        }
    }

    /// フォルダをゴミ箱に移すと、配下ごとゴミ箱に入る。後片付けは返った URL の項目だけを消す
    @Test func movesFoldersToTheTrash() async throws {
        let dir = try TemporaryDirectory()
        let name = "trash-folder-test-\(UUID().uuidString)"
        dir.makeDirectory(name)
        dir.write(name + "/a.txt", "a")
        let host = try dir.makeHost()

        let trashed = try await host.moveToTrash(at: path(name))
        #expect(!dir.exists(name))
        let inner = trashed.appending(path: "a.txt", directoryHint: .notDirectory)
        #expect(FileManager.default.contents(atPath: inner.path(percentEncoded: false)) == Data("a".utf8))
        try removeFromTrash(trashed)
    }

    /// ゴミ箱の代わりのディレクトリ（テストと UI テスト。設計 10.2）を渡すと、ユーザーのゴミ箱に触れずにそこへ移す
    @Test func movesItemsIntoTheTrashDirectoryWhenGiven() async throws {
        let dir = try TemporaryDirectory()
        let trash = try TemporaryDirectory()
        dir.makeDirectory("src")
        dir.write("src/a.txt", "a")
        dir.write("a.txt", "b")
        let host = try LocalWorkspaceHost(folder: dir.url, trashDirectory: trash.url.appending(path: "Trash"))

        let first = try await host.moveToTrash(at: path("src/a.txt"))
        try await host.trashItem(at: path("a.txt"))
        _ = try await host.moveToTrash(at: path("src"))
        #expect(first.lastPathComponent == "a.txt")
        #expect(dir.storedNames().isEmpty)
        let names = trash.storedNames(in: "Trash")
        #expect(names.count == 3)
        #expect(names.contains("a.txt") && names.contains("src"))
        // 同じ名前は、後ろに UUID を足して入れる
        #expect(names.contains { $0.hasPrefix("a.txt ") })
        await #expect(throws: WorkspaceError.itemNotFound(path("missing"))) {
            try await host.trashItem(at: path("missing"))
        }
    }
}
