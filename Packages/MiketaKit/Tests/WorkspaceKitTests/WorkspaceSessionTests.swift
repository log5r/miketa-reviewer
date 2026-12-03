import Foundation
import Synchronization
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }

/// 受け取った変化を記録する部品。受け取ったときのツリーの状態も記録する
@MainActor
private final class RecordingReceiver: WorkspaceChangeReceiving {
    private(set) var received: [WorkspaceChange] = []
    /// 受け取ったとき、ツリーのルートが読み込み中だったか（ツリーが先に受け取ったことの確認）
    private(set) var rootWasLoading: [Bool] = []
    private let tree: FileTree
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(tree: FileTree) {
        self.tree = tree
    }

    func workspaceDidChange(_ change: WorkspaceChange) {
        received.append(change)
        rootWasLoading.append(tree.root.isLoading)
        let ready = waiters.filter { $0.count <= received.count }
        waiters.removeAll { $0.count <= received.count }
        ready.forEach { $0.continuation.resume() }
    }

    func waitForChanges(_ count: Int) async {
        guard received.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

@MainActor
struct WorkspaceSessionTests {
    private let root = URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory)

    private func makeSession(_ host: FakeWorkspaceHost, clock: ManualClock = ManualClock()) -> WorkspaceSession {
        WorkspaceSession(rootURL: root, host: host, clock: clock, makeTextDocument: FakeTextDocumentFactory().make)
    }

    @Test func keepsRootURLAsGiven() {
        let session = makeSession(FakeWorkspaceHost())
        #expect(session.rootURL == root)
        #expect(session.watchStatus == .idle)
    }

    @Test func startsWatchingBeforeReadingRoot() async {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        let session = makeSession(host)

        session.start()
        #expect(session.watchStatus == .starting)
        await waitUntil { session.watchStatus == .watching }
        await session.fileTree.waitForPendingLoads()

        #expect(host.calls == [.watch, .list(.root)])
        #expect(session.fileTree.root.children?.map(\.name) == ["a.txt"])
        session.close()
        await session.waitUntilClosed()
    }

    @Test func deliversCoalescedChangesToTreeThenReceivers() async {
        let host = FakeWorkspaceHost()
        let clock = ManualClock()
        let session = makeSession(host, clock: clock)
        let receiver = RecordingReceiver(tree: session.fileTree)
        session.addChangeReceiver(receiver)
        session.start()
        await waitUntil { session.watchStatus == .watching }
        await session.fileTree.waitForPendingLoads()

        host.addFile("new.txt")
        host.emit([item("new.txt"), item(".git/HEAD")])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        await receiver.waitForChanges(2)
        await session.fileTree.waitForPendingLoads()

        #expect(Set(receiver.received.map(String.init(describing:))) == Set([
            String(describing: WorkspaceChange.workTree(WorkspaceChangeSet([item("new.txt")]))),
            String(describing: WorkspaceChange.repository),
        ]))
        // 作業ツリーの変化は、ツリーが先に受け取って読み直しを始めている
        let workTreeIndex = receiver.received.firstIndex { if case .workTree = $0 { true } else { false } }!
        #expect(receiver.rootWasLoading[workTreeIndex])
        #expect(session.fileTree.root.children?.map(\.name) == ["new.txt"])
        #expect(host.listedPaths == [.root, .root])   // .git の変化ではツリーを読み直さない
        session.close()
        await session.waitUntilClosed()
    }

    @Test func unavailableWatchStillReadsTree() async {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        host.failWatch(with: .watchUnavailable)
        let session = makeSession(host)

        session.start()
        await waitUntil { session.watchStatus != .starting }
        await session.fileTree.waitForPendingLoads()

        #expect(session.watchStatus == .unavailable)
        #expect(session.fileTree.root.children?.map(\.name) == ["a.txt"])
        session.close()
        #expect(session.watchStatus == .closed)
    }

    @Test func endedWatchBecomesUnavailable() async {
        let host = FakeWorkspaceHost()
        let session = makeSession(host)
        session.start()
        await waitUntil { session.watchStatus == .watching }

        host.finishWatch()
        await waitUntil { session.watchStatus != .watching }
        #expect(session.watchStatus == .unavailable)
        session.close()
        await session.waitUntilClosed()
    }

    @Test func closeStopsWatchingAndLoading() async {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        host.hold("")
        let session = makeSession(host)
        session.start()
        await host.waitUntilHeld("")

        session.close()
        await session.waitUntilClosed()
        await host.waitForWatchTermination()
        host.release("")
        await session.fileTree.waitForPendingLoads()

        #expect(session.watchStatus == .closed)
        #expect(host.isWatchTerminated)
        #expect(session.fileTree.root.children == nil)   // 読み込みの結果は捨てる
        session.start()                                     // 閉じた後は始め直さない
        #expect(session.watchStatus == .closed)
    }

    @Test func closeDuringStartStopsWatchAndDoesNotReadRoot() async {
        let host = FakeWorkspaceHost()
        host.holdWatch()
        let session = makeSession(host)
        session.start()
        await host.waitUntilWatchHeld()

        session.close()
        host.releaseWatch()
        await session.waitUntilClosed()
        await host.waitForWatchTermination()

        #expect(host.calls == [.watch])
        #expect(session.watchStatus == .closed)
    }

    @Test func releasingSessionWithoutCloseStopsWatching() async {
        let host = FakeWorkspaceHost()
        var session: WorkspaceSession? = makeSession(host)
        session?.start()
        await waitUntil { session?.watchStatus == .watching }
        await session?.fileTree.waitForPendingLoads()

        session = nil
        await host.waitForWatchTermination()
        #expect(host.isWatchTerminated)
    }

    @Test(.timeLimit(.minutes(1)))
    func observationsReportTreeRevision() async {
        let host = FakeWorkspaceHost()
        host.addFile("a.txt")
        let session = makeSession(host)
        let tree = session.fileTree
        // UI（T08）と同じく、revision を購読して写しを取る
        var iterator = Observations { tree.revision }.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial == 0)

        session.start()
        var latest = initial
        while tree.root.children == nil {
            latest = await iterator.next()
        }
        #expect(latest == tree.revision)
        #expect(tree.snapshot().children(of: tree.root).map(\.name) == ["a.txt"])
        session.close()
        await session.waitUntilClosed()
    }
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
