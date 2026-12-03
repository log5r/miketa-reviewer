/// 一致する行の連なり。`old` と `new` は列の中の位置
struct MatchRun {
    var old: Int
    var new: Int
    var count: Int
}

/// 比べる範囲（列の中の位置。終わりは含まない）
struct DiffRegion {
    var oldStart: Int
    var oldEnd: Int
    var newStart: Int
    var newEnd: Int

    /// どちらかの側が空か（空なら一致する行はない）
    var hasEmptySide: Bool { oldStart == oldEnd || newStart == newEnd }
}

/// 番号の列 2 つを比べ、一致する行の連なりを集める（設計書 8.2）。
///
/// 集めた連なりは位置の順に並んでいない。呼び出し側が旧側の位置で並べる。
/// 再帰は明示のスタックで行い、10 万行でもスタックを溢れさせない。
struct DiffEngine {
    /// histogram で、出現数がこれを超える行は区間の起点にしない（JGit の既定と同じ）
    static let maximumChainLength: Int32 = 64

    let old: [Int32]
    let new: [Int32]
    let distinctCount: Int
    var budget: DiffBudget
    /// Myers の 1 回の探索の編集距離の上限。nil は上限なし
    let costLimit: Int?

    /// 集めた一致の連なり
    private(set) var runs: [MatchRun] = []
    /// Myers の計算量の上限で範囲を分けたか
    private(set) var hitCostLimit = false

    /// Myers の前向き・後ろ向きの探索の、対角線ごとのもっとも進んだ位置（使い回す）
    private var forward: [Int] = []
    private var backward: [Int] = []
    /// 相手側にない行を除くときの、行の番号ごとの有無（使い回す）
    private var presentInOld: [Bool] = []
    private var presentInNew: [Bool] = []

    init(old: [Int32], new: [Int32], distinctCount: Int, budget: DiffBudget, costLimit: Int?) {
        self.old = old
        self.new = new
        self.distinctCount = distinctCount
        self.budget = budget
        // 上限 0 では範囲を分けても進まないので、1 以上にする
        self.costLimit = costLimit.map { max($0, 1) }
    }

    var wholeRegion: DiffRegion {
        DiffRegion(oldStart: 0, oldEnd: old.count, newStart: 0, newEnd: new.count)
    }

    // MARK: - 共通の先頭と末尾

    /// 範囲の共通の先頭と末尾を一致として集め、範囲から除く
    private mutating func trim(_ region: inout DiffRegion) throws {
        var prefix = 0
        while region.oldStart + prefix < region.oldEnd, region.newStart + prefix < region.newEnd,
              old[region.oldStart + prefix] == new[region.newStart + prefix] {
            prefix += 1
        }
        if prefix > 0 {
            runs.append(MatchRun(old: region.oldStart, new: region.newStart, count: prefix))
            region.oldStart += prefix
            region.newStart += prefix
        }
        var suffix = 0
        while region.oldEnd - suffix > region.oldStart, region.newEnd - suffix > region.newStart,
              old[region.oldEnd - 1 - suffix] == new[region.newEnd - 1 - suffix] {
            suffix += 1
        }
        if suffix > 0 {
            region.oldEnd -= suffix
            region.newEnd -= suffix
            runs.append(MatchRun(old: region.oldEnd, new: region.newEnd, count: suffix))
        }
        try budget.spend(1 + prefix + suffix)
    }

    // MARK: - histogram

    /// histogram（JGit の HistogramDiff の説明に従う）。
    ///
    /// 旧側の範囲の各行の出現数を数え、新側の各行について、出現数のもっとも少ない旧側の行との一致を前後に伸ばして
    /// 共通の区間を作る。区間の中の最小の出現数が少ないものを選び、同じなら長いものを選ぶ。選んだ区間の前後を
    /// 同じ手順で分ける。出現数が上限を超える行だけが共通する範囲は、Myers で比べる。
    mutating func histogram() throws {
        var occurrences = [Int32](repeating: 0, count: distinctCount)
        var firstPosition = [Int32](repeating: -1, count: distinctCount)
        var nextPosition = [Int32](repeating: -1, count: old.count)
        var stack = [wholeRegion]

        while var region = stack.popLast() {
            try trim(&region)
            if region.hasEmptySide { continue }

            // 旧側の範囲の出現数と、同じ行の位置の連鎖（前から順）
            for position in stride(from: region.oldEnd - 1, through: region.oldStart, by: -1) {
                let id = Int(old[position])
                occurrences[id] += 1
                nextPosition[position] = firstPosition[id]
                firstPosition[id] = Int32(position)
            }
            try budget.spend(region.oldEnd - region.oldStart)

            var best: (old: Int, new: Int, count: Int, occurrences: Int32)?
            var hasCommonLine = false
            var newPosition = region.newStart
            while newPosition < region.newEnd {
                let id = Int(new[newPosition])
                let count = occurrences[id]
                if count == 0 {
                    newPosition += 1
                    continue
                }
                hasCommonLine = true
                if count > Self.maximumChainLength || count > best?.occurrences ?? .max {
                    newPosition += 1
                    continue
                }
                var nextNewPosition = newPosition + 1
                var oldPosition = Int(firstPosition[id])
                while oldPosition >= 0 {
                    // 一致を前後に伸ばす
                    var oldStart = oldPosition, newStart = newPosition
                    while oldStart > region.oldStart, newStart > region.newStart,
                          old[oldStart - 1] == new[newStart - 1] {
                        oldStart -= 1
                        newStart -= 1
                    }
                    var oldEnd = oldPosition + 1, newEnd = newPosition + 1
                    while oldEnd < region.oldEnd, newEnd < region.newEnd, old[oldEnd] == new[newEnd] {
                        oldEnd += 1
                        newEnd += 1
                    }
                    var regionOccurrences = count
                    for position in oldStart..<oldEnd {
                        regionOccurrences = min(regionOccurrences, occurrences[Int(old[position])])
                    }
                    try budget.spend(1 + 2 * (oldEnd - oldStart))

                    let length = oldEnd - oldStart
                    if let current = best {
                        if regionOccurrences < current.occurrences
                            || (regionOccurrences == current.occurrences && length > current.count) {
                            best = (oldStart, newStart, length, regionOccurrences)
                        }
                    } else {
                        best = (oldStart, newStart, length, regionOccurrences)
                    }
                    nextNewPosition = max(nextNewPosition, newEnd)
                    oldPosition = Int(nextPosition[oldPosition])
                }
                newPosition = nextNewPosition
            }

            // 次の範囲のために数え直す
            for position in region.oldStart..<region.oldEnd {
                let id = Int(old[position])
                occurrences[id] = 0
                firstPosition[id] = -1
            }

            if let best {
                runs.append(MatchRun(old: best.old, new: best.new, count: best.count))
                stack.append(DiffRegion(
                    oldStart: best.old + best.count, oldEnd: region.oldEnd,
                    newStart: best.new + best.count, newEnd: region.newEnd))
                stack.append(DiffRegion(
                    oldStart: region.oldStart, oldEnd: best.old,
                    newStart: region.newStart, newEnd: best.new))
            } else if hasCommonLine {
                try compareWithMyers(region)
            }
        }
    }

    // MARK: - Myers

    /// 相手側にない行を除いてから、範囲を Myers で比べる（仕様 10.4 の最悪ケースへの対策）。
    ///
    /// 相手側にない行は一致しえないので、除いた列で求めた一致を元の位置に戻しても結果は変わらず、
    /// 最小性も保たれる。histogram では除かない（出現数 0 の行は区間の起点にならず、除くと前後に伸ばす一致が
    /// 離れた行をつなぎ、git との一致が下がった。T26 の固定例でファイル単位 66.5% → 61.2%）。
    mutating func compareWithMyers(_ region: DiffRegion) throws {
        var region = region
        try trim(&region)
        if region.hasEmptySide { return }

        if presentInOld.isEmpty {
            presentInOld = [Bool](repeating: false, count: distinctCount)
            presentInNew = [Bool](repeating: false, count: distinctCount)
        }
        for position in region.oldStart..<region.oldEnd { presentInOld[Int(old[position])] = true }
        for position in region.newStart..<region.newEnd { presentInNew[Int(new[position])] = true }
        var oldPositions: [Int] = [], oldSequence: [Int32] = []
        for position in region.oldStart..<region.oldEnd where presentInNew[Int(old[position])] {
            oldPositions.append(position)
            oldSequence.append(old[position])
        }
        var newPositions: [Int] = [], newSequence: [Int32] = []
        for position in region.newStart..<region.newEnd where presentInOld[Int(new[position])] {
            newPositions.append(position)
            newSequence.append(new[position])
        }
        for position in region.oldStart..<region.oldEnd { presentInOld[Int(old[position])] = false }
        for position in region.newStart..<region.newEnd { presentInNew[Int(new[position])] = false }
        try budget.spend(2 * (region.oldEnd - region.oldStart + region.newEnd - region.newStart))

        if oldSequence.count == region.oldEnd - region.oldStart, newSequence.count == region.newEnd - region.newStart {
            try myers(region)
            return
        }
        if oldSequence.isEmpty || newSequence.isEmpty { return }

        var reduced = DiffEngine(
            old: oldSequence, new: newSequence, distinctCount: distinctCount, budget: budget, costLimit: costLimit)
        try reduced.myers(reduced.wholeRegion)
        budget = reduced.budget
        hitCostLimit = hitCostLimit || reduced.hitCostLimit
        for run in reduced.runs {
            for offset in 0..<run.count {
                runs.append(MatchRun(old: oldPositions[run.old + offset], new: newPositions[run.new + offset], count: 1))
            }
        }
    }

    private enum Split {
        /// 中央の snake。旧側 `oldStart..<oldEnd` と新側 `newStart..<newEnd` が一致する（空のこともある）
        case snake(oldStart: Int, newStart: Int, oldEnd: Int, newEnd: Int)
        /// 計算量の上限で、この点で範囲を分けた
        case cut(old: Int, new: Int)
    }

    /// Myers（1986）の線形空間の分割統治
    private mutating func myers(_ region: DiffRegion) throws {
        var stack = [region]
        while var region = stack.popLast() {
            try trim(&region)
            if region.hasEmptySide { continue }
            switch try middleSnake(region) {
            case let .snake(oldStart, newStart, oldEnd, newEnd):
                if oldEnd > oldStart {
                    runs.append(MatchRun(old: oldStart, new: newStart, count: oldEnd - oldStart))
                }
                stack.append(DiffRegion(
                    oldStart: oldEnd, oldEnd: region.oldEnd, newStart: newEnd, newEnd: region.newEnd))
                stack.append(DiffRegion(
                    oldStart: region.oldStart, oldEnd: oldStart, newStart: region.newStart, newEnd: newStart))
            case let .cut(oldPosition, newPosition):
                stack.append(DiffRegion(
                    oldStart: oldPosition, oldEnd: region.oldEnd, newStart: newPosition, newEnd: region.newEnd))
                stack.append(DiffRegion(
                    oldStart: region.oldStart, oldEnd: oldPosition, newStart: region.newStart, newEnd: newPosition))
            }
        }
    }

    /// 中央の snake を探す（範囲の外の座標に直して返す）
    private mutating func middleSnake(_ region: DiffRegion) throws -> Split {
        let n = region.oldEnd - region.oldStart
        let m = region.newEnd - region.newStart
        // 探す編集距離は、終点に届く距離か、計算量の上限の次まで
        let maximumDistance = min((n + m + 1) / 2, costLimit.map { $0 + 1 } ?? .max)
        let size = 2 * maximumDistance + 3
        if forward.count < size {
            forward = [Int](repeating: -1, count: size)
            backward = [Int](repeating: -1, count: size)
        }
        let offset = maximumDistance + 1
        let split = try old.withUnsafeBufferPointer { old in
            try new.withUnsafeBufferPointer { new in
                try forward.withUnsafeMutableBufferPointer { forward in
                    try backward.withUnsafeMutableBufferPointer { backward in
                        try Self.searchMiddleSnake(
                            old: old.baseAddress! + region.oldStart, new: new.baseAddress! + region.newStart,
                            n: n, m: m,
                            forward: forward.baseAddress! + offset, backward: backward.baseAddress! + offset,
                            costLimit: costLimit, budget: &budget)
                    }
                }
            }
        }
        switch split {
        case let .snake(oldStart, newStart, oldEnd, newEnd):
            return .snake(
                oldStart: region.oldStart + oldStart, newStart: region.newStart + newStart,
                oldEnd: region.oldStart + oldEnd, newEnd: region.newStart + newEnd)
        case let .cut(oldPosition, newPosition):
            hitCostLimit = true
            return .cut(old: region.oldStart + oldPosition, new: region.newStart + newPosition)
        }
    }

    /// 中央の snake を探す。
    ///
    /// 範囲の中の座標で、x は旧側、y は新側の位置、対角線 k は x - y。前向きは (0, 0) から、後ろ向きは
    /// (n, m) から逆向きに進み、それぞれ対角線ごとにもっとも進んだ x を持つ（後ろ向きは終わりからの距離）。
    /// `forward` と `backward` は対角線で引けるように、中央をずらしたポインタで受け取る。
    /// 範囲の外に出る動きは採らない（範囲の外の点を経る道は最短にならない）。届かない対角線は -1 にする。
    /// 呼ぶ前に共通の先頭と末尾を除いてあるので、どちらの側も空でなければ編集距離は 2 以上で、分けた範囲は
    /// どちらも元より小さい。
    private static func searchMiddleSnake(
        old: UnsafePointer<Int32>, new: UnsafePointer<Int32>, n: Int, m: Int,
        forward: UnsafeMutablePointer<Int>, backward: UnsafeMutablePointer<Int>,
        costLimit: Int?, budget: inout DiffBudget
    ) throws -> Split {
        let delta = n - m
        let deltaIsOdd = delta & 1 != 0

        for distance in 0...((n + m + 1) / 2) {
            if let costLimit, distance > costLimit {
                return cut(forward: forward, distance: distance - 1)
            }

            // 前向き
            var diagonal = -distance
            while diagonal <= distance {
                guard var x = furthestStart(in: forward, diagonal: diagonal, distance: distance, n: n, m: m) else {
                    forward[diagonal] = -1
                    diagonal += 2
                    continue
                }
                var y = x - diagonal
                let startX = x, startY = y
                while x < n, y < m, old[x] == new[y] {
                    x += 1
                    y += 1
                }
                try budget.spend(1 + x - startX)
                forward[diagonal] = x
                if deltaIsOdd {
                    let reverse = delta - diagonal
                    if reverse >= -(distance - 1), reverse <= distance - 1 {
                        let reached = backward[reverse]
                        if reached >= 0, x + reached >= n {
                            return .snake(oldStart: startX, newStart: startY, oldEnd: x, newEnd: y)
                        }
                    }
                }
                diagonal += 2
            }

            // 後ろ向き
            diagonal = -distance
            while diagonal <= distance {
                guard var x = furthestStart(in: backward, diagonal: diagonal, distance: distance, n: n, m: m) else {
                    backward[diagonal] = -1
                    diagonal += 2
                    continue
                }
                var y = x - diagonal
                let startX = x, startY = y
                while x < n, y < m, old[n - 1 - x] == new[m - 1 - y] {
                    x += 1
                    y += 1
                }
                try budget.spend(1 + x - startX)
                backward[diagonal] = x
                if !deltaIsOdd {
                    let forwardDiagonal = delta - diagonal
                    if forwardDiagonal >= -distance, forwardDiagonal <= distance {
                        let reached = forward[forwardDiagonal]
                        if reached >= 0, x + reached >= n {
                            return .snake(oldStart: n - x, newStart: m - y, oldEnd: n - startX, newEnd: m - startY)
                        }
                    }
                }
                diagonal += 2
            }
        }
        preconditionFailure("Myers の探索が終点に届かなかった")
    }

    /// 対角線 `diagonal` で、距離 `distance` の編集を 1 つ足した直後の、もっとも進んだ x。範囲の外なら nil
    @inline(__always)
    private static func furthestStart(
        in values: UnsafeMutablePointer<Int>, diagonal: Int, distance: Int, n: Int, m: Int
    ) -> Int? {
        if distance == 0 { return 0 }
        var best = -1
        // 下へ（新側の行を足す）: 対角線 diagonal + 1 から。x は変わらず y が 1 増える
        if diagonal < distance {
            let x = values[diagonal + 1]
            if x >= 0, x - diagonal <= m {
                best = x
            }
        }
        // 右へ（旧側の行を除く）: 対角線 diagonal - 1 から。x が 1 増える
        if diagonal > -distance {
            let previous = values[diagonal - 1]
            if previous >= 0, previous + 1 <= n, previous + 1 > best {
                best = previous + 1
            }
        }
        return best >= 0 ? best : nil
    }

    /// 計算量の上限に達したとき、前向きの探索でもっとも進んだ点で範囲を分ける
    private static func cut(forward: UnsafeMutablePointer<Int>, distance: Int) -> Split {
        var bestX = 0, bestY = 0
        var diagonal = -distance
        while diagonal <= distance {
            let x = forward[diagonal]
            let y = x - diagonal
            if x >= 0, x + y > bestX + bestY {
                bestX = x
                bestY = y
            }
            diagonal += 2
        }
        return .cut(old: bestX, new: bestY)
    }
}
