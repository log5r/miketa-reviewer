/// 2 つのテキストの行差分を計算する（設計書 8.2、仕様 4.4、10.4）。
///
/// 最悪ケースへの対策は、共通の先頭と末尾の除去、相手側にない行の除去（Myers で比べる範囲だけ）、
/// Myers の計算量の上限、全体の時間切れ、キャンセルである（設計書 8.2）。
public enum LineDiffer {
    /// 行差分を計算する。時間切れは `ContinuousClock` で測る。
    ///
    /// - Throws: キャンセルされたら `CancellationError`。時間切れは投げずに `.timedOut` の結果を返す
    @concurrent
    public static func diff(
        from old: DiffText, to new: DiffText, options: LineDiffOptions = LineDiffOptions()
    ) async throws -> LineDiff {
        try await diff(from: old, to: new, options: options, clock: ContinuousClock())
    }

    /// 行差分を計算する。時間切れを `clock` で測る（テストで時計を差し替えるため）
    @concurrent
    public static func diff<C: Clock<Duration>>(
        from old: DiffText, to new: DiffText, options: LineDiffOptions, clock: C
    ) async throws -> LineDiff {
        var isExpired: (() -> Bool)?
        if let timeLimit = options.timeLimit {
            let deadline = clock.now.advanced(by: timeLimit)
            isExpired = { clock.now >= deadline }
        }
        do {
            return try compute(from: old, to: new, options: options, budget: DiffBudget(isExpired: isExpired))
        } catch is DiffTimedOut {
            return LineDiff(
                changes: [LineChange(old: 0..<old.lineCount, new: 0..<new.lineCount)],
                approximation: .timedOut)
        }
    }

    static func compute(
        from oldText: DiffText, to newText: DiffText, options: LineDiffOptions, budget: DiffBudget
    ) throws -> LineDiff {
        try budget.check()
        var budget = budget
        let lines = try InternedLines(old: oldText, new: newText, budget: &budget)

        var engine = DiffEngine(
            old: lines.old, new: lines.new, distinctCount: lines.distinctCount,
            budget: budget, costLimit: options.myersCostLimit)
        switch options.algorithm {
        case .histogram: try engine.histogram()
        case .myers: try engine.compareWithMyers(engine.wholeRegion)
        }

        // 一致の間を変更にする
        var changes: [LineChange] = []
        var nextOld = 0, nextNew = 0
        for run in engine.runs.sorted(by: { $0.old < $1.old }) {
            if run.old > nextOld || run.new > nextNew {
                changes.append(LineChange(old: nextOld..<run.old, new: nextNew..<run.new))
            }
            nextOld = run.old + run.count
            nextNew = run.new + run.count
        }
        if lines.old.count > nextOld || lines.new.count > nextNew {
            changes.append(LineChange(old: nextOld..<lines.old.count, new: nextNew..<lines.new.count))
        }
        if options.slidesChanges {
            budget = engine.budget
            changes = try ChangeSlider(old: oldText, new: newText, lines: lines)
                .slide(changes, budget: &budget)
        }

        // 比較の回数が確かめる間隔に届かずに終わったときも、キャンセルされた要求の結果は返さない
        try Task.checkCancellation()
        return LineDiff(changes: changes, approximation: engine.hitCostLimit ? .costLimited : nil)
    }
}
