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

        // 名前変更（元と先の両方のパスが届く）。ゴミ箱に入れるので名前はテストごとに一意にする
        let renamed = path("renamed-\(UUID().uuidString).txt")
        _ = try await host.moveItem(at: path("modified.txt"), to: renamed)
        #expect(try await eventually { collector.paths.contains(renamed) })

        // 削除（ゴミ箱）。後片付けは、ゴミ箱に実際に入った項目（返った URL）だけを消す
        let trashed = try await host.moveToTrash(at: renamed)
        try removeFromTrash(trashed)

        // ディレクトリの作成と、その名前変更は配下の見直しとして届く
        try await host.createDirectory(at: path("dir"))
        _ = try await host.writeFile(Data(), to: path("dir/inner.txt"), precondition: .absent)
        #expect(try await eventually { collector.paths.contains(path("dir/inner.txt")) })
        _ = try await host.moveItem(at: path("dir"), to: path("dir2"))
        #expect(try await eventually {
            collector.elements.joined().contains(FileSystemEvent(path: path("dir2"), scope: .subtree))
        })
    }

    /// 保存の一時ファイルはワークスペースの外に作るので、監視には置き換え先のパスだけが届く
    @Test func savingDeliversOnlyTargetPaths() async throws {
        let dir = try TemporaryDirectory()
        dir.write("existing.txt", "old")
        let host = try dir.makeHost()
        let collector = Collector(try await host.watchChanges(excluding: []))
        defer { collector.stop() }

        let stamp = try #require(try await host.stamp(at: path("existing.txt")))
        _ = try await host.writeFile(Data("new".utf8), to: path("existing.txt"), precondition: .unchanged(stamp))
        _ = try await host.writeFile(Data("created".utf8), to: path("created.txt"), precondition: .absent)
        dir.write("marker.txt")
        #expect(try await eventually {
            collector.paths.isSuperset(of: [path("existing.txt"), path("created.txt"), path("marker.txt")])
        })
        try await Task.sleep(for: .milliseconds(300))   // 遅れて届くものも含めて確かめる
        let allowed: Set<WorkspacePath> = [.root, path("existing.txt"), path("created.txt"), path("marker.txt")]
        #expect(collector.paths.isSubset(of: allowed), "一時ファイルのイベント: \(collector.paths.subtracting(allowed))")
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

        // 削除も届く（同じパスなので、削除の後に届いた通知に含まれることで確かめる）。作成の通知が遅れて届いても
        // 取り違えないよう、目印を書いて届くのを待ってから数える（FSEvents は起きた順に届けるので、目印より前の通知は
        // それまでに届いている）。数えるのは削除の前にする。削除の後に数えると、通知がその前に届いたとき（遅い機械）に取りこぼす
        dir.write("sync.txt")
        #expect(try await eventually { collector.paths.contains(path("sync.txt")) })
        let countBefore = collector.elements.count
        try runShell("rm external.txt", in: dir.path)
        #expect(try await eventually {
            collector.elements.dropFirst(countBefore).contains { batch in batch.contains { $0.path == path("external.txt") } }
        })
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

        /// `range` の間に届いた作業ツリーの変化
        func workTreeChanges(in range: Range<Int>) -> WorkspaceChangeSet {
            var changes = WorkspaceChangeSet()
            for change in collector.elements[range] {
                if case .workTree(let set) = change { changes.formUnion(set) }
            }
            return changes
        }
        func hasNoGitPaths(in range: Range<Int>) -> Bool {
            let changes = workTreeChanges(in: range)
            return changes.items.union(changes.subtrees).allSatisfy { $0.components.first != ".git" }
        }
        /// 目印を書き、`start` 以降の作業ツリーの系統に出るまで待って、それまでに届いた数を返す。FSEvents は起きた順に届け、
        /// まとめは作業ツリーの変化より前に記録した .repository を先に流すので（設計 3.5）、目印が出た時点で、それより前の
        /// 操作による通知はすべて届いている
        func settle(_ marker: String, since start: Int) async throws -> Int {
            dir.write(marker)
            #expect(try await eventually {
                workTreeChanges(in: start..<collector.elements.count).scope(affecting: path(marker)) != nil
            })
            return collector.elements.count
        }

        // 監視を始める前の準備（一時ディレクトリと .git を作った）の通知が、始めた後に届くことがある。ルートの配下の
        // 見直しになり、.git にも及ぶので .repository も流れる。目印で区切り、確かめる区間から外す
        let start = try await settle("marker0.txt", since: 0)

        // 無視する名前だけを変える区間。.repository は流れず、作業ツリーにも .git のパスは出ない
        try runShell("""
            echo l > .git/index.lock && rm .git/index.lock && \
            echo o > .git/objects/ab/cdef && echo f > .git/FETCH_HEAD && echo m > .git/COMMIT_EDITMSG && \
            mkdir -p .git/miketa && echo i > .git/miketa/index
            """, in: dir.path)
        let ignoredEnd = try await settle("marker1.txt", since: start)
        #expect(!collector.elements[start..<ignoredEnd].contains(.repository))
        #expect(workTreeChanges(in: start..<ignoredEnd).items.contains(path("marker1.txt")))
        #expect(hasNoGitPaths(in: start..<ignoredEnd))

        // .git 内の意味のある変化の区間。.repository で届き、作業ツリーには混ざらない
        try runShell("echo 'ref: refs/heads/other' > .git/HEAD && echo x > .git/refs/new", in: dir.path)
        let headEnd = try await settle("marker2.txt", since: ignoredEnd)
        #expect(collector.elements[ignoredEnd..<headEnd].contains(.repository))
        #expect(hasNoGitPaths(in: ignoredEnd..<headEnd))
    }
}
