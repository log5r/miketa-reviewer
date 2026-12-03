import Foundation

extension CoalescingPolicy {
    /// 状態の保存のまとめ方（設計書 7.2）。分割の幅のドラッグなどの連続した変化を 1 回の書き込みにする
    public static let stateSaving = CoalescingPolicy(quietPeriod: .seconds(1), maximumDelay: .seconds(5))
}

/// 1 つのワークスペースの状態ファイル（`workspace.json`、`window-state.json`）を読み、変更をまとめて保存する
/// （設計書 7.1、7.2）。ウィンドウごとに 1 つ作る。
///
/// - 最初に `load()` を 1 回呼ぶ。読んだ状態は `windowState` で得る
/// - 変更は `update(_:)` で伝える。値が変わったときだけ、まとめる間隔の後に書く
/// - 閉じるときは `saveNow()`、終了時は `flush()` を呼ぶ
///
/// 書き込みはメインアクターの外で動き（`StateFile.save` は `@concurrent`）、前の書き込みが終わってから次を始める。
/// 前の書き込みは、同じ状態のディレクトリを受け持つキーパーのすべてで共有し、`load()` はそれが終わるのを待ってから読む
/// （閉じたウィンドウのキーパーが書いている間に、同じフォルダを開き直したとき）。書き込みの失敗はログに残して続ける。
@MainActor
public final class WorkspaceStateKeeper {
    public let workspaceID: WorkspaceID
    /// 状態のディレクトリ（`workspaces/<識別子>/`）
    public let directoryURL: URL
    /// 現在の状態。`load()` の前は既定値
    public private(set) var windowState = WindowState()
    /// `load()` を済ませたか
    public private(set) var isLoaded = false

    private let metadataFile: StateFile<WorkspaceMetadata>
    private let windowStateFile: StateFile<WindowState>
    private let clock: ElapsedClock
    private let now: @Sendable () -> Date
    private let writeWindowState: @Sendable (WindowState) async throws -> Void

    private var schedule: CoalescingSchedule<ElapsedClock.Instant>
    private var timer: Task<Void, Never>?
    private var timerGeneration = 0
    /// このキーパーが最後に始めた書き込み（`flush()` で待つ）
    private var lastWrite: Task<Void, Never>?
    /// 状態のディレクトリごとの、最後に始めた書き込み。同じディレクトリのキーパーで共有し、次の書き込みと読み込みはこれの完了を待つ
    private static var lastWritesByDirectory: [String: Task<Void, Never>] = [:]
    private var directoryKey: String { directoryURL.standardizedFileURL.path(percentEncoded: false) }
    /// 最後に書き込みを始めた（か、読んだ）状態。同じ値は書かない。書き込みに失敗したら nil にして、次に必ず書く。
    /// ファイルがなかったときや退避したときは既定値になるので、変更せずに閉じても既定値のファイルを作らない
    private var lastWrittenState: WindowState? = WindowState()

    /// 本番の構成（`ContinuousClock`、`.stateSaving`）
    public convenience init(storage: StateStorage, workspaceID: WorkspaceID) {
        self.init(storage: storage, workspaceID: workspaceID, clock: ContinuousClock())
    }

    public convenience init<C: Clock<Duration>>(
        storage: StateStorage,
        workspaceID: WorkspaceID,
        clock: C,
        policy: CoalescingPolicy = .stateSaving,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let directory = storage.workspaceDirectoryURL(for: workspaceID)
        let windowStateFile = StateFile<WindowState>(url: directory.appending(path: "window-state.json", directoryHint: .notDirectory))
        self.init(
            directoryURL: directory, workspaceID: workspaceID, clock: clock, policy: policy, now: now,
            writeWindowState: { try await windowStateFile.save($0) }
        )
    }

    /// テストで書き込みを差し替えられる初期化
    init<C: Clock<Duration>>(
        directoryURL: URL,
        workspaceID: WorkspaceID,
        clock: C,
        policy: CoalescingPolicy,
        now: @escaping @Sendable () -> Date,
        writeWindowState: @escaping @Sendable (WindowState) async throws -> Void
    ) {
        self.workspaceID = workspaceID
        self.directoryURL = directoryURL
        metadataFile = StateFile(url: directoryURL.appending(path: "workspace.json", directoryHint: .notDirectory))
        windowStateFile = StateFile(url: directoryURL.appending(path: "window-state.json", directoryHint: .notDirectory))
        self.clock = ElapsedClock(clock)
        self.now = now
        self.writeWindowState = writeWindowState
        schedule = CoalescingSchedule(policy: policy)
    }

    // MARK: - 読み込み

    /// `window-state.json` を読み、`workspace.json` の日時を更新して書く（書き込みは待たない）。最初に 1 回呼ぶ。
    ///
    /// 読めないファイルは `StateFile` が退避し、既定の状態で開く。
    public func load() async {
        // 同じディレクトリで書いている途中に読むと、一時ファイルを異常終了の残りとして消すか、古い状態を読む
        await Self.waitForWrites(in: directoryKey)
        let stateResult = await windowStateFile.load()
        let metadataResult = await metadataFile.load()
        windowState = stateResult.value
        lastWrittenState = stateResult.value
        isLoaded = true

        var metadata = metadataResult.value
        let date = now()
        metadata.originalPath = workspaceID.normalizedPath
        if metadata.createdAt == nil { metadata.createdAt = date }
        metadata.lastOpenedAt = date
        let metadataFile = metadataFile
        let updatedMetadata = metadata
        enqueueWrite(description: "workspace metadata") { try await metadataFile.save(updatedMetadata) }
    }

    // MARK: - 保存

    /// 状態を変える。値が変わったときだけ、まとめる間隔の後に書く。
    public func update(_ body: (inout WindowState) -> Void) {
        var state = windowState
        body(&state)
        guard state != windowState else { return }
        windowState = state
        schedule.record(at: clock.now())
        startTimerIfNeeded()
    }

    /// 予約を待たずに書き込みを始める。書き込みの完了は待たない（閉じるとき）
    public func saveNow() {
        stopTimer()
        writePendingState()
    }

    /// 予約を待たずに書き込みを始め、これまでに始めた書き込みがすべて終わるまで待つ（終了時）
    public func flush() async {
        saveNow()
        await waitForWrites()
    }

    /// これまでに始めた書き込みがすべて終わるまで待つ
    func waitForWrites() async {
        while let write = lastWrite {
            await write.value
            // 待っている間に新しい書き込みが始まっていなければ終わり
            if lastWrite == write { break }
        }
    }

    /// 同じディレクトリでこれまでに始まった書き込み（ほかのキーパーのものを含む）がすべて終わるまで待つ
    private static func waitForWrites(in directoryKey: String) async {
        while let write = lastWritesByDirectory[directoryKey] {
            await write.value
            if lastWritesByDirectory[directoryKey] == write {
                lastWritesByDirectory[directoryKey] = nil
            }
        }
    }

    // MARK: - まとめる

    private func startTimerIfNeeded() {
        guard timer == nil, schedule.isPending else { return }
        timerGeneration += 1
        let generation = timerGeneration
        timer = Task { [weak self] in
            await self?.runTimer(generation: generation)
        }
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func runTimer(generation: Int) async {
        while let deadline = schedule.deadline {
            do {
                try await clock.sleep(until: deadline)
            } catch {
                return    // 止められた。timer は止めた側が片付けた
            }
            guard generation == timerGeneration else { return }
            if schedule.isDue(at: clock.now()) {
                writePendingState()
            }
        }
        if generation == timerGeneration {
            timer = nil
        }
    }

    /// 溜めた変更を書く。前回書いたものと同じなら書かない
    private func writePendingState() {
        schedule.reset()
        let state = windowState
        guard state != lastWrittenState else { return }
        lastWrittenState = state
        let write = writeWindowState
        enqueueWrite(description: "window state", onFailure: { [weak self] in
            // 次の変更か保存の要求で、最新の状態を書き直す
            self?.lastWrittenState = nil
        }) {
            try await write(state)
        }
    }

    /// 前の書き込みの完了を待ってから `operation` を始める
    private func enqueueWrite(
        description: StaticString,
        onFailure: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @Sendable () async throws -> Void
    ) {
        let key = directoryKey
        let previous = Self.lastWritesByDirectory[key]
        let write = Task {
            await previous?.value
            do {
                try await operation()
            } catch {
                stateLogger.error("Could not save \(description, privacy: .public): \(String(describing: error), privacy: .private)")
                onFailure?()
            }
        }
        lastWrite = write
        Self.lastWritesByDirectory[key] = write
        // 終わった書き込みを表から外す（後に別の書き込みが始まっていれば、そちらを残す）
        Task {
            await write.value
            if Self.lastWritesByDirectory[key] == write {
                Self.lastWritesByDirectory[key] = nil
            }
        }
    }
}

/// 作った時点からの経過時間で表す時計。任意の `Clock` を型を消して持つ
struct ElapsedClock: Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let elapsed: @Sendable () -> Duration
    private let sleepUntil: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(_ clock: C) {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleepUntil = { offset in try await clock.sleep(until: start.advanced(by: offset), tolerance: nil) }
    }

    func now() -> Instant { Instant(offset: elapsed()) }

    func sleep(until deadline: Instant) async throws {
        try await sleepUntil(deadline.offset)
    }
}
