import Foundation
import Synchronization
import Testing
@testable import WorkspaceKit

/// 状態の読み込みと、まとめて保存する仕組み（設計書 7.2）。
@MainActor
struct WorkspaceStateKeeperTests {
    private let directory: StateTestDirectory
    private let storage: StateStorage
    private let workspaceID = WorkspaceID(normalizedPath: "/Users/example/Project")

    init() throws {
        directory = try StateTestDirectory()
        storage = StateStorage(rootURL: directory.url)
    }

    nonisolated private static let firstDate = Date(timeIntervalSince1970: 1_796_259_723)
    nonisolated private static let secondDate = Date(timeIntervalSince1970: 1_796_346_123)

    private func layout(width: Double, collapsed: Bool = false) -> WindowLayout {
        WindowLayout(selectedNavigator: "files", sidebar: PaneLayout(isCollapsed: collapsed, width: width))
    }

    /// 書き込みを記録する偽物と、その記録
    private func makeRecordingKeeper(
        clock: ManualClock = ManualClock(),
        write: (@Sendable (WindowState) async throws -> Void)? = nil
    ) -> (WorkspaceStateKeeper, AsyncStream<WindowState>) {
        let (stream, continuation) = AsyncStream.makeStream(of: WindowState.self)
        let keeper = WorkspaceStateKeeper(
            directoryURL: storage.workspaceDirectoryURL(for: workspaceID),
            workspaceID: workspaceID,
            clock: clock,
            policy: .stateSaving,
            now: { Self.firstDate },
            writeWindowState: { state in
                try await write?(state)
                continuation.yield(state)
            }
        )
        return (keeper, stream)
    }

    // MARK: - 読み込みと workspace.json

    @Test func loadingWithoutFilesGivesDefaultAndRecordsWorkspace() async throws {
        let keeper = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock(), now: { Self.firstDate })

        await keeper.load()
        await keeper.flush()

        // 変更していないので、既定値の window-state.json は作らない
        #expect(directory.names(in: keeper.directoryURL) == ["workspace.json"])
        #expect(keeper.isLoaded)
        #expect(keeper.windowState == WindowState())
        #expect(keeper.directoryURL == storage.workspaceDirectoryURL(for: workspaceID))
        let metadata = await StateFile<WorkspaceMetadata>(url: keeper.directoryURL.appending(path: "workspace.json")).load()
        #expect(metadata.outcome == .loaded)
        #expect(metadata.value == WorkspaceMetadata(originalPath: "/Users/example/Project", createdAt: Self.firstDate, lastOpenedAt: Self.firstDate))
    }

    @Test func reopeningKeepsCreationDateAndUpdatesLastOpened() async throws {
        let first = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock(), now: { Self.firstDate })
        await first.load()
        await first.flush()

        let second = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock(), now: { Self.secondDate })
        await second.load()
        await second.flush()

        let metadata = await StateFile<WorkspaceMetadata>(url: second.directoryURL.appending(path: "workspace.json")).load().value
        #expect(metadata.createdAt == Self.firstDate)
        #expect(metadata.lastOpenedAt == Self.secondDate)
    }

    @Test func savedStateIsLoadedByNextKeeper() async throws {
        let first = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        await first.load()
        first.update { $0.layout = layout(width: 250, collapsed: true) }
        await first.flush()

        let second = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        await second.load()

        #expect(second.windowState.layout == layout(width: 250, collapsed: true))
    }

    @Test func unreadableWindowStateOpensWithDefault() async throws {
        let workspaceDirectory = storage.workspaceDirectoryURL(for: workspaceID)
        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
        try Data(#"{"formatVersion": 999}"#.utf8).write(to: workspaceDirectory.appending(path: "window-state.json"))
        let keeper = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())

        await keeper.load()
        await keeper.flush()

        #expect(keeper.windowState == WindowState())
        let names = directory.names(in: workspaceDirectory)
        #expect(names.contains { $0.hasPrefix("window-state.unreadable-") })
        #expect(names.contains("workspace.json"))
    }

    // MARK: - まとめる間隔

    /// 最後の変更から 1 秒、新しい変更がなければ書く。それまでの変更は 1 回にまとまる。
    @Test func writesAfterQuietPeriod() async throws {
        let clock = ManualClock()
        let (keeper, writes) = makeRecordingKeeper(clock: clock)
        var written = writes.makeAsyncIterator()

        keeper.update { $0.layout = layout(width: 200) }
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(400))
        keeper.update { $0.layout = layout(width: 220) }
        keeper.update { $0.layout = layout(width: 240) }
        clock.advance(by: .milliseconds(600))       // 1.0 秒。最後の変更から 0.6 秒なのでまだ書かない
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(399))       // 1.399 秒
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(1))         // 1.4 秒で書く

        #expect(await written.next()?.layout == layout(width: 240))
        await keeper.waitForWrites()
        keeper.saveNow()                            // 書いたものと同じなので書かない
        await keeper.waitForWrites()
        keeper.update { $0.layout = layout(width: 300) }
        keeper.saveNow()
        #expect(await written.next()?.layout == layout(width: 300))   // 間に余分な書き込みがない
    }

    /// 変更が続いても、最初の変更から 5 秒で書く（ドラッグ中の連続した変化）。
    @Test func writesByMaximumDelayEvenIfChangesContinue() async throws {
        let clock = ManualClock()
        let (keeper, writes) = makeRecordingKeeper(clock: clock)
        var written = writes.makeAsyncIterator()

        keeper.update { $0.layout = layout(width: 200) }
        await clock.waitForSleepers()
        for step in 1...9 {                         // 0.5 秒ごとに 4.5 秒まで変える
            clock.advance(by: .milliseconds(500))
            keeper.update { $0.layout = layout(width: 200 + Double(step)) }
            await clock.waitForSleepers()
        }
        clock.advance(by: .milliseconds(500))       // 5 秒

        #expect(await written.next()?.layout == layout(width: 209))
    }

    @Test func unchangedUpdateDoesNotScheduleWrite() async throws {
        let clock = ManualClock()
        let (keeper, writes) = makeRecordingKeeper(clock: clock)
        var written = writes.makeAsyncIterator()

        keeper.update { _ in }
        keeper.update { $0.layout = WindowLayout() }
        keeper.saveNow()
        keeper.update { $0.layout = layout(width: 100) }
        keeper.saveNow()

        // 最初に書かれるのは、実際に変わった状態
        #expect(await written.next()?.layout == layout(width: 100))
    }

    /// 変更して元に戻した状態は、読んだものと同じなので書かない。
    @Test func revertingToLoadedStateDoesNotWrite() async throws {
        let seed = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        await seed.load()
        seed.update { $0.layout = layout(width: 250) }
        await seed.flush()
        let windowStateURL = seed.directoryURL.appending(path: "window-state.json")
        let before = try FileManager.default.attributesOfItem(atPath: windowStateURL.path(percentEncoded: false))[.modificationDate] as? Date

        let keeper = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        await keeper.load()
        keeper.update { $0.layout = layout(width: 300) }
        keeper.update { $0.layout = layout(width: 250) }
        await keeper.flush()

        let after = try FileManager.default.attributesOfItem(atPath: windowStateURL.path(percentEncoded: false))[.modificationDate] as? Date
        #expect(before == after)
        #expect(directory.names(in: seed.directoryURL).sorted() == ["window-state.json", "workspace.json"])
    }

    // MARK: - 閉じるときと終了時

    @Test func saveNowWritesWithoutWaitingForQuietPeriod() async throws {
        let (keeper, writes) = makeRecordingKeeper()
        var written = writes.makeAsyncIterator()

        keeper.update { $0.layout = layout(width: 180) }
        keeper.saveNow()

        #expect(await written.next()?.layout == layout(width: 180))
    }

    @Test func flushWaitsForWriteToFinish() async throws {
        let keeper = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        await keeper.load()
        keeper.update { $0.layout = layout(width: 333) }

        await keeper.flush()

        let saved = await StateFile<WindowState>(url: keeper.directoryURL.appending(path: "window-state.json")).load()
        #expect(saved.value.layout == layout(width: 333))
    }

    /// 前の書き込みが終わる前に次を求めても、書き込みは求めた順に行い、古い状態が新しい状態を上書きしない。
    @Test func writesHappenInRequestedOrder() async throws {
        let gate = Gate()
        let order = Mutex<[Double]>([])
        let (keeper, _) = makeRecordingKeeper { state in
            let width = state.layout.sidebar?.width ?? 0
            if width == 1 {
                await gate.wait()                   // 最初の書き込みを止めておく
            }
            order.withLock { $0.append(width) }
        }

        keeper.update { $0.layout = layout(width: 1) }
        keeper.saveNow()
        keeper.update { $0.layout = layout(width: 2) }
        keeper.saveNow()
        keeper.update { $0.layout = layout(width: 3) }
        keeper.saveNow()
        await gate.waitUntilWaiting()
        #expect(order.withLock { $0 }.isEmpty)
        gate.open()
        await keeper.flush()

        #expect(order.withLock { $0 } == [1, 2, 3])
    }

    @Test func writesToRealFileInRequestedOrder() async throws {
        let keeper = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        await keeper.load()
        for width in stride(from: 100.0, through: 120.0, by: 1) {
            keeper.update { $0.layout = layout(width: width) }
            keeper.saveNow()
        }
        await keeper.flush()

        let saved = await StateFile<WindowState>(url: keeper.directoryURL.appending(path: "window-state.json")).load()
        #expect(saved.value.layout == layout(width: 120))
    }

    /// 同じワークスペースのほかのキーパー（閉じたウィンドウ）が書いている間は、読むのを待つ（設計書 7.2）。
    /// 待たないと、書いている途中の一時ファイルを異常終了の残りとして消すか、書き終わる前の古い状態を読む
    @Test(.timeLimit(.minutes(1))) func loadWaitsForWritesOfAnotherKeeperOfTheSameWorkspace() async throws {
        let gate = Gate()
        let file = StateFile<WindowState>(url: storage.workspaceDirectoryURL(for: workspaceID).appending(path: "window-state.json"))
        let (closing, _) = makeRecordingKeeper { state in
            await gate.wait()                       // 閉じたウィンドウの書き込みを止めておく
            try await file.save(state)
        }
        closing.update { $0.layout = layout(width: 7) }
        closing.saveNow()
        await gate.waitUntilWaiting()

        let reopened = WorkspaceStateKeeper(storage: storage, workspaceID: workspaceID, clock: ManualClock())
        let loading = Task { await reopened.load() }
        // 待たない作りなら、この間に読み終える（待つ作りでは、門を開くまで読み終えない）
        try await Task.sleep(for: .milliseconds(200))
        #expect(!reopened.isLoaded)
        gate.open()
        await loading.value

        #expect(reopened.windowState.layout == layout(width: 7))
        await closing.flush()
        await reopened.flush()
    }

    // MARK: - 失敗

    /// 書き込みに失敗しても止まらず、次の保存の要求で最新の状態を書き直す。
    @Test func failedWriteIsRetriedWithLatestState() async throws {
        struct WriteFailed: Error {}
        let attempts = Mutex(0)
        let (keeper, writes) = makeRecordingKeeper { _ in
            let attempt = attempts.withLock { count in
                count += 1
                return count
            }
            if attempt == 1 { throw WriteFailed() }
        }
        var written = writes.makeAsyncIterator()

        keeper.update { $0.layout = layout(width: 10) }
        await keeper.flush()                        // 失敗する（ログに残して続ける）
        keeper.saveNow()                            // 変更がなくても、失敗した状態を書き直す

        #expect(await written.next()?.layout == layout(width: 10))
        #expect(attempts.withLock { $0 } == 2)
    }
}

/// 開くまで待たせる門
private final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        var watchers: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (resumeNow, watchers): (Bool, [CheckedContinuation<Void, Never>]) = state.withLock { state in
                if state.isOpen { return (true, []) }
                state.waiters.append(continuation)
                let watchers = state.watchers
                state.watchers = []
                return (false, watchers)
            }
            watchers.forEach { $0.resume() }
            if resumeNow { continuation.resume() }
        }
    }

    /// 誰かが `wait()` で待つまで待つ
    func waitUntilWaiting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state in
                if !state.waiters.isEmpty { return true }
                state.watchers.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        waiters.forEach { $0.resume() }
    }
}
