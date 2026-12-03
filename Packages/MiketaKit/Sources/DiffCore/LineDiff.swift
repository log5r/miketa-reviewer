/// 行差分の 1 つの変更（設計書 8.2）。行番号は 0 始まり。片側が空なら追加か削除。
public struct LineChange: Sendable, Hashable {
    /// 旧側の行の範囲
    public var old: Range<Int>
    /// 新側の行の範囲
    public var new: Range<Int>

    public init(old: Range<Int>, new: Range<Int>) {
        self.old = old
        self.new = new
    }
}

/// 2 つのテキストの行差分（設計書 8.2）。
public struct LineDiff: Sendable, Hashable {
    /// 計算を打ち切ったときの印
    public enum Approximation: Sendable, Hashable {
        /// Myers の計算量の上限で範囲を分けた。差分としては正しいが、最小とは限らない
        case costLimited
        /// 全体の時間切れ。全行を 1 つの変更にした（ファイル全体が変更）
        case timedOut
    }

    /// 変更。位置の順に並び、重ならず、隣り合わない（間に一致する行が 1 行以上ある）
    public var changes: [LineChange]
    /// 打ち切りの印。nil なら打ち切っていない
    public var approximation: Approximation?

    public init(changes: [LineChange], approximation: Approximation? = nil) {
        self.changes = changes
        self.approximation = approximation
    }
}

/// 行差分のアルゴリズム（仕様 4.4、DF-12）。
public enum DiffAlgorithm: Sendable, Hashable, CaseIterable {
    /// 既定。JGit の HistogramDiff の説明に従う
    case histogram
    /// Myers（1986）の線形空間の分割統治
    case myers
}

/// 行差分の設定（設計書 8.2）。
public struct LineDiffOptions: Sendable, Hashable {
    /// 暫定の Myers の計算量の上限（設計書 11 章）
    public static let defaultMyersCostLimit = 1024
    /// 暫定の全体の時間切れ（設計書 11 章。VS Code と同じ 5 秒）
    public static let defaultTimeLimit = Duration.seconds(5)

    public var algorithm: DiffAlgorithm
    /// Myers の 1 回の探索の編集距離の上限。nil は上限なし（最小の差分。git の `--minimal` と同じ変更行数）
    public var myersCostLimit: Int?
    /// 全体の時間切れ。nil は時間切れなし
    public var timeLimit: Duration?
    /// 後処理（片側だけの変更の位置のずらし）をするか。false は後処理の前後を比べるテスト用
    public var slidesChanges: Bool

    public init(
        algorithm: DiffAlgorithm = .histogram,
        myersCostLimit: Int? = Self.defaultMyersCostLimit,
        timeLimit: Duration? = Self.defaultTimeLimit,
        slidesChanges: Bool = true
    ) {
        self.algorithm = algorithm
        self.myersCostLimit = myersCostLimit
        self.timeLimit = timeLimit
        self.slidesChanges = slidesChanges
    }
}
