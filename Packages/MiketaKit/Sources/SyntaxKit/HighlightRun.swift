/// ハイライトの 1 区間（設計書 8.3）。範囲は UTF-16 単位。
public struct HighlightRun: Sendable, Hashable {
    public var range: Range<Int>
    public var kind: TokenKind

    public init(range: Range<Int>, kind: TokenKind) {
        self.range = range
        self.kind = kind
    }
}

/// 同じ範囲や入れ子の範囲に複数のキャプチャが重なったときの決め方（クエリの書き方の流儀）。
///
/// どちらでも、内側（短い）の範囲が外側の範囲より優先する。同じ範囲のときだけ、パターンの順で決める。
public enum HighlightPrecedence: Sendable, Hashable {
    /// クエリで先に書いたパターンが勝つ（tree-sitter の `tree-sitter highlight` の流儀。tree-sitter-json など）
    case firstPatternWins
    /// クエリで後に書いたパターンが勝つ（nvim-treesitter の流儀。tree-sitter-swift など）
    case lastPatternWins
}

/// キャプチャの集まりを、重ならない `HighlightRun` の列にする。
struct HighlightPainter {
    struct Capture {
        /// 塗る範囲（クエリの範囲に切り詰めたもの）
        var range: Range<Int>
        /// 切り詰める前の長さ。内側の範囲を優先するために使う（切り詰めた長さで比べると、範囲の端で結果が変わる）
        var length: Int
        var kind: TokenKind
        var patternIndex: Int
    }

    private static let kinds = TokenKind.allCases

    /// `captures`（`range` の中に切り詰め済み）を塗り分ける。結果は位置の順で、重ならず、
    /// 隣り合う同じ種別の区間はつなげる。塗らない部分は含めない。
    static func runs(
        for captures: [Capture], in range: Range<Int>, precedence: HighlightPrecedence
    ) throws -> [HighlightRun] {
        guard !range.isEmpty, !captures.isEmpty else { return [] }
        // 長い範囲から塗り、短い範囲で上書きする。同じ長さなら、勝つパターンを後に塗る
        let ordered = captures.sorted { lhs, rhs in
            if lhs.length != rhs.length { return lhs.length > rhs.length }
            switch precedence {
            case .firstPatternWins: return lhs.patternIndex > rhs.patternIndex
            case .lastPatternWins: return lhs.patternIndex < rhs.patternIndex
            }
        }
        // 0 は塗らない。それ以外は TokenKind.allCases の添字 + 1
        var canvas = [UInt8](repeating: 0, count: range.count)
        let base = range.lowerBound
        for (index, capture) in ordered.enumerated() {
            if index & 0x3FFF == 0 { try Task.checkCancellation() }
            let value = UInt8(kinds.firstIndex(of: capture.kind)! + 1)
            for offset in (capture.range.lowerBound - base)..<(capture.range.upperBound - base) {
                canvas[offset] = value
            }
        }
        try Task.checkCancellation()

        var runs: [HighlightRun] = []
        var start = 0
        while start < canvas.count {
            let value = canvas[start]
            var end = start + 1
            while end < canvas.count, canvas[end] == value { end += 1 }
            if value != 0 {
                runs.append(HighlightRun(range: (base + start)..<(base + end), kind: kinds[Int(value) - 1]))
            }
            start = end
        }
        return runs
    }
}
