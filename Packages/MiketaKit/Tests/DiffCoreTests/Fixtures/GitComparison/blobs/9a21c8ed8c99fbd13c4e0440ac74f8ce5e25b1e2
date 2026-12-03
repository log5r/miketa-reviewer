import Synchronization
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }

struct CoalescingScheduleTests {
    private typealias Instant = ManualClock.Instant
    private func at(_ milliseconds: Int) -> Instant { Instant(offset: .milliseconds(milliseconds)) }

    @Test func waitsForQuietPeriodAfterLastEvent() {
        var schedule = CoalescingSchedule<Instant>(policy: .default)
        #expect(!schedule.isPending)
        #expect(schedule.deadline == nil)

        schedule.record(at: at(0))
        schedule.record(at: at(60))
        #expect(schedule.deadline == at(160))
        #expect(!schedule.isDue(at: at(159)))
        #expect(schedule.isDue(at: at(160)))

        schedule.reset()
        #expect(!schedule.isPending)
        #expect(!schedule.isDue(at: at(1000)))
    }

    @Test func flushesByMaximumDelayEvenIfEventsContinue() {
        var schedule = CoalescingSchedule<Instant>(policy: .default)
        for milliseconds in stride(from: 0, through: 480, by: 40) {
            schedule.record(at: at(milliseconds))
        }
        #expect(schedule.deadline == at(500))
        #expect(schedule.isDue(at: at(500)))
    }
}

struct ChangeFeedEngineTests {
    private func makeEngine() -> (ManualClock, ChangeFeedEngine<ManualClock>, AsyncStream<WorkspaceChange>) {
        let clock = ManualClock()
        let (stream, continuation) = AsyncStream.makeStream(of: WorkspaceChange.self)
        let engine = ChangeFeedEngine(clock: clock, policy: .default, output: continuation)
        return (clock, engine, stream)
    }

    @Test func coalescesEventsArrivingWithinQuietPeriod() async {
        let (clock, engine, stream) = makeEngine()
        var output = stream.makeAsyncIterator()

        await engine.receive([item("a.txt")])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(60))
        await engine.receive([item("b.txt"), item("a.txt")])
        clock.advance(by: .milliseconds(60))        // 120 ms。最後のイベントから 60 ms なのでまだ流さない
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(40))        // 160 ms で流す

        #expect(await output.next() == .workTree(WorkspaceChangeSet([item("a.txt"), item("b.txt")])))
        await engine.finish()
        #expect(await output.next() == nil)         // 1 回にまとまった
    }

    @Test func flushesAtMaximumDelayWhileEventsContinue() async {
        let (clock, engine, stream) = makeEngine()
        var output = stream.makeAsyncIterator()

        // 50 ms ごとに書き込みが続く。静かな時間は来ないが、500 ms で必ず流れる
        for index in 0..<10 {
            await engine.receive([item("file\(index).txt")])
            await clock.waitForSleepers()
            clock.advance(by: .milliseconds(50))
        }

        let expected = WorkspaceChangeSet((0..<10).map { item("file\($0).txt") })
        #expect(await output.next() == .workTree(expected))
        #expect(clock.now == ManualClock.Instant(offset: .milliseconds(500)))
        await engine.finish()
        #expect(await output.next() == nil)
    }

    @Test func separatesRepositoryChannelAndDropsIgnoredNames() async {
        let (clock, engine, stream) = makeEngine()
        var output = stream.makeAsyncIterator()

        await engine.receive([item(".git/index.lock"), item(".git/objects/ab/cd"), item(".git/FETCH_HEAD")])
        await engine.receive([item(".git/HEAD"), item("src/a.swift"), item(".git/refs/heads/main")])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))

        // 同時に期限が来たら .repository を先に流す（作業ツリーの変化が流れた時点で、それより前の .repository は流れている）
        #expect(await output.next() == .repository)
        #expect(await output.next() == .workTree(WorkspaceChangeSet([item("src/a.swift")])))
        await engine.finish()
        #expect(await output.next() == nil)
    }

    /// 作業ツリーの変化が続いて上限で先に期限が来ても、それより前に記録した .repository を先に流す（設計 3.5）。
    /// 系統ごとの期限だけなら、作業ツリーは 500 ms、.repository は 550 ms で、順序が逆転する
    @Test(.timeLimit(.minutes(1))) func flushesPendingRepositoryBeforeWorkTreeAtMaximumDelay() async {
        let (clock, engine, stream) = makeEngine()
        var output = stream.makeAsyncIterator()

        for index in 0...5 {                        // 0 ms から 80 ms ごとに 400 ms まで
            await engine.receive([item("file\(index).txt")])
            await clock.waitForSleepers()
            clock.advance(by: .milliseconds(index < 5 ? 80 : 50))
        }
        await engine.receive([item(".git/HEAD")])   // 450 ms
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(30))
        await engine.receive([item("marker.txt")])  // 480 ms
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(20))        // 500 ms で作業ツリーの上限が来る

        #expect(await output.next() == .repository)
        let expected = WorkspaceChangeSet((0...5).map { item("file\($0).txt") } + [item("marker.txt")])
        #expect(await output.next() == .workTree(expected))
        #expect(clock.now == ManualClock.Instant(offset: .milliseconds(500)))
        await engine.finish()
        #expect(await output.next() == nil)         // .repository は 1 回だけ
    }

    @Test func ignoredEventsAloneProduceNothing() async {
        let (_, engine, stream) = makeEngine()
        var output = stream.makeAsyncIterator()
        await engine.receive([item(".git/index.lock"), item("vendor/.git/index")])
        await engine.finish()
        #expect(await output.next() == nil)
    }

    @Test func flushesSeparateBatchesAfterQuietPeriods() async {
        let (clock, engine, stream) = makeEngine()
        var output = stream.makeAsyncIterator()

        await engine.receive([item("a.txt")])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        #expect(await output.next() == .workTree(WorkspaceChangeSet([item("a.txt")])))

        await engine.receive([item("b.txt")])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        #expect(await output.next() == .workTree(WorkspaceChangeSet([item("b.txt")])))
        await engine.finish()
    }
}

/// 監視の偽物。テストがイベントを流し、購読の終了を記録する
private final class FakeWatcher: FileChangeWatching {
    private struct State {
        var continuation: AsyncStream<[FileSystemEvent]>.Continuation?
        var excluded: [WorkspacePath] = []
        var terminated = false
    }

    private let state = Mutex(State())

    var excluded: [WorkspacePath] { state.withLock { $0.excluded } }
    var terminated: Bool { state.withLock { $0.terminated } }

    func watchChanges(excluding directories: [WorkspacePath]) async throws -> AsyncStream<[FileSystemEvent]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [FileSystemEvent].self)
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.terminated = true } }
        state.withLock {
            $0.continuation = continuation
            $0.excluded = directories
        }
        return stream
    }

    // 継続の操作は錠の外で行う（finish が onTermination を同期で呼び、錠を取り直すため）
    private var continuation: AsyncStream<[FileSystemEvent]>.Continuation? { state.withLock { $0.continuation } }
    func send(_ events: [FileSystemEvent]) { continuation?.yield(events) }
    func finish() { continuation?.finish() }
}

struct FileChangeFeedTests {
    @Test func passesExclusionsAndFlushesPendingChangesWhenWatchEnds() async throws {
        let watcher = FakeWatcher()
        let feed = FileChangeFeed(watcher: watcher, clock: ManualClock())
        var output = try await feed.start().makeAsyncIterator()
        #expect(watcher.excluded == FileEventClassifier.hostExclusions)

        watcher.send([item("a.txt")])
        watcher.send([item("a.txt"), FileSystemEvent(path: path("dir"), scope: .subtree), item("dir/b.txt")])
        watcher.finish()

        let expected = WorkspaceChangeSet([item("a.txt"), FileSystemEvent(path: path("dir"), scope: .subtree)])
        #expect(await output.next() == .workTree(expected))
        #expect(await output.next() == nil)
    }

    @Test func stopsWatchingWhenConsumerStops() async throws {
        let watcher = FakeWatcher()
        let feed = FileChangeFeed(watcher: watcher, clock: ManualClock())
        let stream = try await feed.start()
        let consumer = Task { for await _ in stream {} }
        consumer.cancel()
        await consumer.value

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !watcher.terminated, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(watcher.terminated)
    }
}
