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

    /// 始める前の履歴は流さない。監視を始める直前の書き込みは、イベント ID が振られるのが始めた後になって届くことがあるので、
    /// 別の監視に届くのを待ち、ID が振られたことを確かめてから始める
    @Test func doesNotDeliverChangesFromBeforeWatchStarted() async throws {
        let dir = try TemporaryDirectory()
        let host = try dir.makeHost()
        let earlier = Collector(try await host.watchChanges(excluding: []))
        dir.write("before.txt")
        #expect(try await eventually { earlier.paths.contains(path("before.txt")) })
        earlier.stop()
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
        /// ルートの見直し（通知の欠落、監視を始める前の準備の通知）が混ざったか。混ざった区間は名前ごとの分類を確かめられない
        func hasRootRescan(in range: Range<Int>) -> Bool { workTreeChanges(in: range).subtrees.contains(.root) }

        /// 目印を書き、目印そのものの通知（.item）が届くまで待って、それまでに届いた数を返す。FSEvents は起きた順に届け、
        /// 変化の流れは作業ツリーの変化より前に記録した .repository を先に流すので（設計 3.5）、目印が届いた時点で、それより
        /// 前の操作による通知はすべて届いている。目印がルートの見直しに吸収されたら区切りにならないので、新しい目印を書き直す
        var markerCount = 0
        func settle() async throws -> Int {
            for _ in 0..<5 {
                markerCount += 1
                let marker = "marker\(markerCount).txt"
                let from = collector.elements.count
                dir.write(marker)
                var arrived = false
                _ = try await eventually {
                    let changes = workTreeChanges(in: from..<collector.elements.count)
                    arrived = changes.items.contains(path(marker))
                    return arrived || changes.subtrees.contains(.root)
                }
                if arrived { return collector.elements.count }
            }
            Issue.record("区切りの目印が届かない")
            return collector.elements.count
        }
        /// `operation` の通知を、目印で閉じた区間で受ける。ルートの見直しが混ざった試行は合否に使わず、やり直す
        func receiveInSegment(_ operation: (Int) throws -> Void) async throws -> Range<Int>? {
            var start = try await settle()
            for attempt in 0..<3 {
                try operation(attempt)
                let end = try await settle()
                if !hasRootRescan(in: start..<end) { return start..<end }
                start = end
            }
            Issue.record("ルートの見直しが混ざらない区間を作れない")
            return nil
        }

        // 監視を始める前の準備（一時ディレクトリと .git を作った）の通知が、始めた後に届くことがある。最初の目印で区切り、
        // 確かめる区間から外す（receiveInSegment が最初に目印を待つ）

        // 無視する名前だけを変える。.repository は流れず、作業ツリーにも .git のパスは出ない
        let ignored = try await receiveInSegment { _ in
            try runShell("""
                echo l > .git/index.lock && rm .git/index.lock && \
                echo o > .git/objects/ab/cdef && echo f > .git/FETCH_HEAD && echo m > .git/COMMIT_EDITMSG && \
                mkdir -p .git/miketa && echo i > .git/miketa/index
                """, in: dir.path)
        }
        if let ignored {
            #expect(!collector.elements[ignored].contains(.repository))
            #expect(hasNoGitPaths(in: ignored))
        }

        // .git 内の意味のある変化。.repository で届き、作業ツリーには混ざらない（やり直すときは別の内容で書く）
        let head = try await receiveInSegment { attempt in
            try runShell("echo 'ref: refs/heads/other\(attempt)' > .git/HEAD && echo x > .git/refs/new\(attempt)", in: dir.path)
        }
        if let head {
            #expect(collector.elements[head].contains(.repository))
            #expect(hasNoGitPaths(in: head))
        }
    }
}
