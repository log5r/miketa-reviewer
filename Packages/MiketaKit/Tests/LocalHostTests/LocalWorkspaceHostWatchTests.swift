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
    /// 別の監視に届くのを待ち、ID が振られたことを確かめてから始める。通知の欠落でルートの見直しが混ざった試行は、
    /// before.txt が届かないことを確かめられないので、新しいディレクトリでやり直す
    @Test func doesNotDeliverChangesFromBeforeWatchStarted() async throws {
        for _ in 0..<3 {
            let dir = try TemporaryDirectory()
            let host = try dir.makeHost()
            let earlier = Collector(try await host.watchChanges(excluding: []))
            dir.write("before.txt")
            let before = try await eventually { earlier.paths.contains(path("before.txt")) }
            // 一時ディレクトリを作った通知（ルート）が届くのは構わない。before.txt が個別に届かず、見直しに含まれたときだけやり直す
            let earlierRescanned = earlier.hasRootRescan
            earlier.stop()
            guard before else {
                if earlierRescanned { continue }
                Issue.record("最初の監視に before.txt が届かない")
                return
            }

            let collector = Collector(try await host.watchChanges(excluding: []))
            dir.write("after.txt")
            // FSEvents は起きた順に届けるので、after.txt が届いた時点で、流れるなら before.txt も届いている
            let after = try await eventually { collector.paths.contains(path("after.txt")) }
            let batches = collector.elements
            collector.stop()
            func isRootRescan(_ event: FileSystemEvent) -> Bool { event.path == .root && event.scope == .subtree }
            // 届いたら、ルートの見直しと一緒でも失敗にする
            let delivered = batches.contains { $0.contains { $0.path == path("before.txt") } }
            #expect(!delivered)
            if delivered { return }
            // after.txt までにルートの見直しがあれば、before.txt がそれに含まれたかもしれず、判定できないのでやり直す
            let afterIndex = batches.firstIndex { $0.contains { $0.path == path("after.txt") } }
            let checked = afterIndex.map { batches[...$0] } ?? batches[...]
            if checked.contains(where: { $0.contains(where: isRootRescan) }) { continue }
            #expect(after)
            return
        }
        Issue.record("ルートの見直しが混ざらない試行を作れない")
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
        let recorder = RecordingWatcher(host)
        let feed = FileChangeFeed(watcher: recorder, clock: ContinuousClock())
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
        /// 作業ツリーの出力に .git のパスがないか。出力ごとに調べる（まとめると、後のルートの見直しが前の漏れを吸収する）
        func hasNoGitPaths(in range: Range<Int>) -> Bool {
            collector.elements[range].allSatisfy { change in
                guard case .workTree(let set) = change else { return true }
                return set.items.union(set.subtrees).allSatisfy { $0.components.first != ".git" }
            }
        }
        /// ルートの見直し（通知の欠落、監視を始める前の準備の通知）が混ざったか。混ざった区間は名前ごとの分類を確かめられない
        func hasRootRescan(in range: Range<Int>) -> Bool {
            collector.elements[range].contains { change in
                if case .workTree(let set) = change { return set.subtrees.contains(.root) }
                return false
            }
        }

        /// 目印を書き、目印そのもの（.item）を含む出力が届くまで待って、その出力の直後の位置と、変化の流れに入る前の通知で
        /// 目印を含むものの直後の位置を返す。FSEvents は起きた順に届け、変化の流れは作業ツリーの変化より前に記録した
        /// .repository を先に流すので（設計 3.5）、入る前の目印までの通知による出力は、出力の目印までに出ている。区間の端は
        /// 件数の読み直しではなく目印で決める（後から届いたものを含めない）。出力ごとに調べ、目印が同じ出力のルートの見直しに
        /// 吸収されていたら区切りにならないので、新しい目印を書き直す
        var markerCount = 0
        func settle() async throws -> (output: Int, input: Int) {
            for _ in 0..<5 {
                markerCount += 1
                let marker = path("marker\(markerCount).txt")
                let from = collector.elements.count
                let inputFrom = recorder.batches.count
                // 目印を含む通知の後は、目印の出力を確かめるまで次の通知を変化の流れに渡さない（目印より後の入力による出力が、
                // 目印の出力より前に混ざらないように）
                recorder.holdAfter(marker)
                defer { recorder.release() }
                dir.write(marker.description)
                var boundary: Int?
                var absorbed = false
                _ = try await eventually {
                    let elements = collector.elements
                    for index in from..<elements.count {
                        guard case .workTree(let set) = elements[index] else { continue }
                        if set.items.contains(marker) {
                            boundary = index + 1
                            return true
                        }
                        if set.subtrees.contains(.root) { absorbed = true }
                    }
                    return absorbed
                }
                guard let boundary else { continue }
                let batches = recorder.batches
                guard let inputIndex = batches.indices.dropFirst(inputFrom).first(where: { batches[$0].contains { $0.path == marker } }) else {
                    Issue.record("出力に出た目印が、入る前の通知に見当たらない")
                    return (boundary, batches.count)
                }
                return (boundary, inputIndex + 1)
            }
            Issue.record("区切りの目印が届かない")
            return (collector.elements.count, recorder.batches.count)
        }
        /// 変化の流れに入る前の通知に、名前ごとの分類を確かめられないもの（ルートの見直し、FSEvents がまとめた `.git` 自体の
        /// 通知）があったか。`.git` 自体の通知は、有効な Git のファイルを含むので正しく .repository になる
        func hasAmbiguousInput(in range: Range<Int>) -> Bool {
            recorder.batches[range].joined().contains { event in
                (event.path == .root && event.scope == .subtree) || event.path == path(".git")
            }
        }
        /// `operation` の通知を、目印で閉じた区間で受ける。作業ツリーに .git のパスが出たら、どの試行でも失敗にする。
        /// .repository の出どころを確かめられない入力が混ざった試行は合否に使わず、やり直す
        func receiveInSegment(_ operation: (Int) throws -> Void) async throws -> Range<Int>? {
            var (start, inputStart) = try await settle()
            for attempt in 0..<3 {
                try operation(attempt)
                let (end, inputEnd) = try await settle()
                #expect(hasNoGitPaths(in: start..<end))
                if !hasRootRescan(in: start..<end), !hasAmbiguousInput(in: inputStart..<inputEnd) { return start..<end }
                (start, inputStart) = (end, inputEnd)
            }
            Issue.record("分類を確かめられる区間を作れない")
            return nil
        }

        // 監視を始める前の準備（一時ディレクトリと .git を作った）の通知が、始めた後に届くことがある。最初の目印で区切り、
        // 確かめる区間から外す（receiveInSegment が最初に目印を待つ）

        // 無視する名前だけを変える。.repository は流れず、作業ツリーにも .git のパスは出ない
        // やり直すときも同じ変化（作成を含む）が起きるよう、.git/miketa は消してから作り、objects には新しい名前で書く
        let ignored = try await receiveInSegment { attempt in
            try runShell("""
                rm -rf .git/miketa && \
                echo l > .git/index.lock && rm .git/index.lock && \
                echo o > .git/objects/ab/cdef\(attempt) && echo f > .git/FETCH_HEAD && echo m > .git/COMMIT_EDITMSG && \
                mkdir .git/miketa && echo i > .git/miketa/index
                """, in: dir.path)
        }
        if let ignored {
            #expect(!collector.elements[ignored].contains(.repository))
            #expect(hasNoGitPaths(in: ignored))
        }

        // .git 内の意味のある変化は .repository で届き、作業ツリーには混ざらない。HEAD と refs は区間を分け、どちらかの通知が
        // 欠けても、もう一方で通らないようにする（やり直すときは別の内容で書く）
        let head = try await receiveInSegment { attempt in
            try runShell("echo 'ref: refs/heads/other\(attempt)' > .git/HEAD", in: dir.path)
        }
        if let head {
            #expect(collector.elements[head].contains(.repository))
            #expect(hasNoGitPaths(in: head))
        }
        let refs = try await receiveInSegment { attempt in
            try runShell("echo x > .git/refs/new\(attempt)", in: dir.path)
        }
        if let refs {
            #expect(collector.elements[refs].contains(.repository))
            #expect(hasNoGitPaths(in: refs))
        }
    }
}
