/// 長い計算の途中で、キャンセルと全体の時間切れを確かめる（設計書 3.2、8.2）。
///
/// 比較の回数を数え、約 `checkInterval` 回ごとに確かめる。
struct DiffBudget {
    static let checkInterval = 4096

    private var remaining = checkInterval
    private let isExpired: (() -> Bool)?

    /// - Parameter isExpired: 全体の時間切れになったか。nil なら時間切れを確かめない
    init(isExpired: (() -> Bool)?) {
        self.isExpired = isExpired
    }

    /// 比較を `amount` 回したことを記録し、間隔に達していれば確かめる
    @inline(__always)
    mutating func spend(_ amount: Int = 1) throws {
        remaining -= amount
        if remaining <= 0 {
            remaining = Self.checkInterval
            try check()
        }
    }

    /// キャンセルなら `CancellationError`、時間切れなら `DiffTimedOut` を投げる
    func check() throws {
        try Task.checkCancellation()
        if let isExpired, isExpired() {
            throw DiffTimedOut()
        }
    }
}

/// 全体の時間切れ（内部で使い、外には `LineDiff.Approximation.timedOut` として返す）
struct DiffTimedOut: Error {}
