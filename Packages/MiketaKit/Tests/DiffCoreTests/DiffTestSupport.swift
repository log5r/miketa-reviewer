import DiffCore
import Synchronization
import Testing

/// 種を固定できる乱数生成器（SplitMix64）。性質に基づくテストを再現できるようにする（設計書 10.1）。
struct SeededRandomNumberGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 読むたびに決まった量だけ進む時計。`onRead` は読んだ回数（1 から）を受け取る
final class SteppingClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let step: Duration
    private let onRead: @Sendable (Int) -> Void
    private let state = Mutex((now: Instant(offset: .zero), reads: 0))

    init(step: Duration, onRead: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.step = step
        self.onRead = onRead
    }

    var reads: Int { state.withLock { $0.reads } }

    var now: Instant {
        let (now, reads) = state.withLock { state in
            let now = state.now
            state.now = now.advanced(by: step)
            state.reads += 1
            return (now, state.reads)
        }
        onRead(reads)
        return now
    }

    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {}
}

extension DiffText {
    /// 行の列をつないで作る。改行のない要素は次の要素と 1 行になる
    init(lines: [String]) {
        self.init(lines.joined())
    }

    /// 分けた行のバイト列
    var lines: [[UInt8]] {
        (0..<lineCount).map { Array(bytes(ofLine: $0)) }
    }
}

/// 差分の形を確かめ、旧側に当てた結果を返す。
///
/// 確かめること: 変更は空でなく、範囲の中にあり、位置の順に並び、重ならず、隣り合わない。
/// 変更の間の一致する行は、両側で同じ数で、同じバイト列である。
func applying(_ diff: LineDiff, to old: DiffText, producing new: DiffText) -> [UInt8] {
    var result: [UInt8] = []
    var nextOld = 0, nextNew = 0
    func copyUnchanged(oldUntil oldEnd: Int, newUntil newEnd: Int) {
        #expect(oldEnd - nextOld == newEnd - nextNew, "一致する行の数が両側で違う")
        for offset in 0..<min(oldEnd - nextOld, newEnd - nextNew) {
            #expect(old.bytes(ofLine: nextOld + offset).elementsEqual(new.bytes(ofLine: nextNew + offset)),
                    "一致とした行が違う: 旧 \(nextOld + offset)、新 \(nextNew + offset)")
            result.append(contentsOf: old.bytes(ofLine: nextOld + offset))
        }
    }
    for (index, change) in diff.changes.enumerated() {
        #expect(!change.old.isEmpty || !change.new.isEmpty, "空の変更")
        #expect(change.old.upperBound <= old.lineCount && change.new.upperBound <= new.lineCount, "範囲の外")
        #expect(change.old.lowerBound >= nextOld && change.new.lowerBound >= nextNew, "順になっていない")
        if index > 0 {
            #expect(change.old.lowerBound > nextOld, "隣り合う変更")
        }
        copyUnchanged(oldUntil: change.old.lowerBound, newUntil: change.new.lowerBound)
        for line in change.new {
            result.append(contentsOf: new.bytes(ofLine: line))
        }
        nextOld = change.old.upperBound
        nextNew = change.new.upperBound
    }
    copyUnchanged(oldUntil: old.lineCount, newUntil: new.lineCount)
    return result
}

extension LineDiff {
    /// 変更した行の数（削除と追加の和）
    var changedLineCount: Int {
        changes.reduce(0) { $0 + $1.old.count + $1.new.count }
    }
}

/// 最長共通部分列の長さ（動的計画法。小さい入力の最小性の確かめに使う）
func longestCommonSubsequenceLength<Line: Equatable>(_ old: [Line], _ new: [Line]) -> Int {
    var previous = [Int](repeating: 0, count: new.count + 1)
    for line in old {
        var current = [Int](repeating: 0, count: new.count + 1)
        for (index, other) in new.enumerated() {
            current[index + 1] = line == other ? previous[index] + 1 : max(previous[index + 1], current[index])
        }
        previous = current
    }
    return previous[new.count]
}
