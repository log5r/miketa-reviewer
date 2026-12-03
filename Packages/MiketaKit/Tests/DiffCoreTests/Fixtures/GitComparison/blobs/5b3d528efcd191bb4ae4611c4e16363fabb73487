/// ホストの監視を分類し、系統ごとにまとめて流す（設計 3.4、3.5）。
///
/// `WorkspaceSession` が 1 つ持ち、流れてきた変化をファイルツリー、開いている文書、索引の順に渡す。
public struct FileChangeFeed<C: Clock<Duration>>: Sendable {
    let watcher: any FileChangeWatching
    let clock: C
    let policy: CoalescingPolicy

    public init(watcher: any FileChangeWatching, clock: C, policy: CoalescingPolicy = .default) {
        self.watcher = watcher
        self.clock = clock
        self.policy = policy
    }

    /// 監視を始めてから返る。消費側が反復をやめると、監視を止める
    public func start() async throws -> AsyncStream<WorkspaceChange> {
        let events = try await watcher.watchChanges(excluding: FileEventClassifier.hostExclusions)
        let (stream, continuation) = AsyncStream.makeStream(of: WorkspaceChange.self)
        let engine = ChangeFeedEngine(clock: clock, policy: policy, output: continuation)
        let pump = Task {
            for await batch in events {
                await engine.receive(batch)
            }
            // ホストの監視が終わったか、消費側がやめた
            await engine.finish()
        }
        continuation.onTermination = { _ in pump.cancel() }
        return stream
    }
}

/// まとめの状態を持ち、期限が来たら流す。状態は値型（`WorkspaceChangeSet`、`CoalescingSchedule`）に置き、
/// このアクターは時計で待つことと、流すことだけを受け持つ
actor ChangeFeedEngine<C: Clock<Duration>> {
    private let clock: C
    private let output: AsyncStream<WorkspaceChange>.Continuation
    private var workTree = WorkspaceChangeSet()
    private var workTreeSchedule: CoalescingSchedule<C.Instant>
    private var repositorySchedule: CoalescingSchedule<C.Instant>
    private var timer: Task<Void, Never>?
    private var finished = false

    init(clock: C, policy: CoalescingPolicy, output: AsyncStream<WorkspaceChange>.Continuation) {
        self.clock = clock
        self.output = output
        workTreeSchedule = CoalescingSchedule(policy: policy)
        repositorySchedule = CoalescingSchedule(policy: policy)
    }

    /// ホストの 1 回の通知を受ける
    func receive(_ events: [FileSystemEvent]) {
        guard !finished else { return }
        let now = clock.now
        for event in events {
            let route = FileEventClassifier.route(event)
            if let workTreeEvent = route.workTree {
                workTree.insert(workTreeEvent)
                workTreeSchedule.record(at: now)
            }
            if route.repository {
                repositorySchedule.record(at: now)
            }
        }
        if timer == nil, workTreeSchedule.isPending || repositorySchedule.isPending {
            timer = Task { await self.runTimer() }
        }
    }

    /// 溜めているものをすぐに流して終える
    func finish() {
        guard !finished else { return }
        flush(force: true)
        finished = true
        timer?.cancel()
        timer = nil
        output.finish()
    }

    private func runTimer() async {
        while !finished, !Task.isCancelled {
            guard let deadline = nextDeadline else {
                timer = nil
                return
            }
            do {
                try await clock.sleep(until: deadline, tolerance: nil)
            } catch {
                return   // キャンセル
            }
            flush(force: false)
        }
    }

    private var nextDeadline: C.Instant? {
        switch (workTreeSchedule.deadline, repositorySchedule.deadline) {
        case let (a?, b?): min(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
    }

    /// 期限の来た系統を流す。作業ツリーの変化を流すときは、保留中の `.repository` を期限が来ていなくても先に流す。
    /// 系統ごとの期限だけでは、作業ツリーの変化が続くと上限で先に期限が来て、順序が逆転しうる。こうすると、作業ツリーの
    /// 変化が流れた時点で、それより前に記録した `.repository` は流れ終わっている（設計 3.5）
    private func flush(force: Bool) {
        let now = clock.now
        let flushesWorkTree = workTreeSchedule.isPending && (force || workTreeSchedule.isDue(at: now))
        if repositorySchedule.isPending, force || flushesWorkTree || repositorySchedule.isDue(at: now) {
            output.yield(.repository)
            repositorySchedule.reset()
        }
        if flushesWorkTree {
            if !workTree.isEmpty { output.yield(.workTree(workTree)) }
            workTree = WorkspaceChangeSet()
            workTreeSchedule.reset()
        }
    }
}
