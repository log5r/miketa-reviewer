import Foundation
import LocalHost
import Testing
import WorkspaceKit

/// FSEvents による監視の結合テスト。
///
/// FSEvents は時間に依存するので、待ち時間の上限を長めに取り、イベントの回数や順序に依存しない形で確かめる。
/// 一時ディレクトリは `/var` → `/private/var` のリンクの下にあり、ホストがパスを正規化することも同時に確かめる。
struct LocalWorkspaceHostWatchTests {
    @Test func deliversCreateModifyDeleteAndRenameFromHostAPI() async throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        let collector = Collector(try await host.watchChanges(excluding: []))
        defer { collector.stop() }

        // 作成（同じプロセスのホストの API による書き込み）
        let stamp = try await host.writeFile(Data("a".utf8), to: path("created.txt"), precondition: .absent)
        #expect(try await eventually { collector.paths.contains(path("created.txt")) })

        // 変更
        _ = try await host.writeFile(Data("b".utf8), to: path("modified.txt"), precondition: .absent)
        #expect(try await eventually { collector.paths.contains(path("modified.txt")) })
        _ = try await host.writeFile(Data("changed".utf8), to: path("created.txt"), precondition: .unchanged(stamp))

        // 名前変更（元と先の両方のパスが届く）
        _ = try await host.moveItem(at: path("modified.txt"), to: path("renamed.txt"))
        #expect(try await eventually { collector.paths.contains(path("renamed.txt")) })

        // 削除（ゴミ箱）
        try await host.trashItem(at: path("renamed.txt"))
        let trashed = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash/renamed.txt")
        try? FileManager.default.removeItem(at: trashed)

        // ディレクトリの作成と、その名前変更は配下の見直しとして届く
        try await host.createDirectory(at: path("dir"))
        _ = try await host.writeFile(Data(), to: path("dir/inner.txt"), precondition: .absent)
        #expect(try await eventually { collector.paths.contains(path("dir/inner.txt")) })
        _ = try await host.moveItem(at: path("dir"), to: path("dir2"))
        #expect(try await eventually {
            collector.elements.joined().contains(FileSystemEvent(path: path("dir2"), scope: .subtree))
        })
    }

    @Test func deliversChangesFromOtherProcesses() async throws {
        let dir = try TemporaryDirectory()
        dir.write("existing.txt", "old")
        let host = try dir.makeHost()
        let collector = Collector(try await host.watchChanges(excluding: []))
        defer { collector.stop() }

        try runShell("echo new > external.txt && echo more >> existing.txt && mkdir sub && echo x > sub/deep.txt", in: dir.path)
        #expect(try await eventually {
            collector.paths.isSuperset(of: [path("external.txt"), path("existing.txt"), path("sub/deep.txt")])
        })

        try runShell("rm external.txt", in: dir.path)
        try await Task.sleep(for: .milliseconds(50))
        let countBefore = collector.elements.count
        // 削除も届く（同じパスなので、新しい通知が来ることで確かめる）
        #expect(try await eventually { collector.elements.count > countBefore })
    }

    @Test func doesNotDeliverChangesFromBeforeWatchStarted() async throws {
        let dir = try TemporaryDirectory()
        dir.write("before.txt")
        let host = try dir.makeHost()
        let collector = Collector(try await host.watchChanges(excluding: []))
        defer { collector.stop() }

        dir.write("after.txt")
        #expect(try await eventually { collector.paths.contains(path("after.txt")) })
        #expect(!collector.paths.contains(path("before.txt")))
    }

    @Test func stopsWhenConsumerStops() async throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        let collector = Collector(try await host.watchChanges(excluding: []))
        dir.write("one.txt")
        #expect(try await eventually { collector.paths.contains(path("one.txt")) })
        collector.stop()
        try await Task.sleep(for: .milliseconds(300))
        let count = collector.elements.count
        dir.write("two.txt")
        try await Task.sleep(for: .milliseconds(500))
        #expect(collector.elements.count == count)
    }

    /// `.git` 内の変化は別の系統で届き、無視する名前では届かない（FileChangeFeed を通す）
    @Test func routesGitDirectoryChangesToRepositoryChannel() async throws {
        let dir = try TemporaryDirectory()
        dir.makeDirectory(".git")
        dir.makeDirectory(".git/objects")
        dir.makeDirectory(".git/objects/ab")
        dir.makeDirectory(".git/refs")
        dir.write(".git/HEAD", "ref: refs/heads/main\n")
        let host = try dir.makeHost()
        let feed = FileChangeFeed(watcher: host, clock: ContinuousClock())
        let collector = Collector(try await feed.start())
        defer { collector.stop() }

        func workTreePaths() -> Set<WorkspacePath> {
            var paths: Set<WorkspacePath> = []
            for change in collector.elements {
                if case .workTree(let set) = change { paths.formUnion(set.items); paths.formUnion(set.subtrees) }
            }
            return paths
        }
        var repositoryCount: Int { collector.elements.filter { $0 == .repository }.count }

        // 無視する名前だけを変え、その後に作業ツリーの目印を書く
        try runShell("""
            echo l > .git/index.lock && rm .git/index.lock && \
            echo o > .git/objects/ab/cdef && echo f > .git/FETCH_HEAD && echo m > .git/COMMIT_EDITMSG && \
            mkdir -p .git/miketa && echo i > .git/miketa/index
            """, in: dir.path)
        dir.write("marker1.txt")
        #expect(try await eventually { workTreePaths().contains(path("marker1.txt")) })
        try await Task.sleep(for: .milliseconds(700))   // まとめの上限（0.5 秒）を超えて待つ
        #expect(repositoryCount == 0)
        #expect(workTreePaths().allSatisfy { $0.components.first != ".git" })

        // .git 内の意味のある変化は .repository で届き、作業ツリーには混ざらない
        try runShell("echo 'ref: refs/heads/other' > .git/HEAD && echo x > .git/refs/new", in: dir.path)
        #expect(try await eventually { repositoryCount > 0 })
        #expect(workTreePaths().allSatisfy { $0.components.first != ".git" })
    }
}
