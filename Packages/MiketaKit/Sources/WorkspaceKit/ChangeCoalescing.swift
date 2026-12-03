/// まとめる間隔（NFR-03、設計 3.5）
public struct CoalescingPolicy: Sendable, Equatable {
    /// 最後のイベントからこの間、新しいイベントがなければ流す
    public var quietPeriod: Duration
    /// 溜め始めてからこの時間がたったら、イベントが続いていても流す
    public var maximumDelay: Duration

    public init(quietPeriod: Duration, maximumDelay: Duration) {
        self.quietPeriod = quietPeriod
        self.maximumDelay = maximumDelay
    }

    public static let `default` = CoalescingPolicy(quietPeriod: .milliseconds(100), maximumDelay: .milliseconds(500))
}

/// 1 つの系統の「いつ流すか」の状態。時計を持たない値型で、時刻は引数で受け取る（設計 3.5）
public struct CoalescingSchedule<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
    public let policy: CoalescingPolicy
    /// 溜め始めた時刻。溜めていなければ nil
    public private(set) var firstEvent: Instant?
    /// 最後にイベントを受けた時刻
    public private(set) var lastEvent: Instant?

    public init(policy: CoalescingPolicy) {
        self.policy = policy
    }

    /// 溜めているイベントがあるか
    public var isPending: Bool { firstEvent != nil }

    /// `now` にイベントを受けたことを記録する
    public mutating func record(at now: Instant) {
        if firstEvent == nil { firstEvent = now }
        lastEvent = now
    }

    /// 流す時刻。溜めていなければ nil
    public var deadline: Instant? {
        guard let firstEvent, let lastEvent else { return nil }
        return min(lastEvent.advanced(by: policy.quietPeriod), firstEvent.advanced(by: policy.maximumDelay))
    }

    /// `now` の時点で流すべきか
    public func isDue(at now: Instant) -> Bool {
        guard let deadline else { return false }
        return deadline <= now
    }

    /// 流した後に呼ぶ
    public mutating func reset() {
        firstEvent = nil
        lastEvent = nil
    }
}
