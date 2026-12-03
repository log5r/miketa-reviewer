/// 行内差分の設定（設計書 8.2、仕様 DF-02）。
public struct InlineDiffOptions: Sendable, Hashable {
    /// 行内の強調を出す類似度の下限。仮の値（仕様 DF-02）で、実データで調整する。この 1 か所に置く
    public static let defaultSimilarityThreshold = 0.4
    /// 行内の強調を出す行の長さの上限（UTF-16 の単位。性能テストで決めた。設計書 8.2）
    public static let defaultMaximumLineLength = 1_000

    public var granularity: InlineGranularity
    public var similarityThreshold: Double
    public var maximumLineLength: Int

    public init(
        granularity: InlineGranularity = .word,
        similarityThreshold: Double = Self.defaultSimilarityThreshold,
        maximumLineLength: Int = Self.defaultMaximumLineLength
    ) {
        self.granularity = granularity
        self.similarityThreshold = similarityThreshold
        self.maximumLineLength = maximumLineLength
    }
}

/// 1 つの変更ブロックの行内差分（設計書 8.2）。
public struct InlineDiff: Sendable, Hashable {
    /// 旧側の行ごとの変わった箇所（行の中の UTF-16 の範囲、位置の順）。nil は行内の強調を出さない
    public var old: [[Range<Int>]?]
    /// 新側の行ごとの変わった箇所
    public var new: [[Range<Int>]?]

    public init(old: [[Range<Int>]?], new: [[Range<Int>]?]) {
        self.old = old
        self.new = new
    }
}

/// 変更ブロックの行内差分を計算する（設計書 8.2、仕様 DF-02、10.4）。
///
/// ブロックの行をつなぎ、行の間に改行のトークンを挟んだ列にして両側を Myers で比べ、結果を行ごとに分ける。
public enum InlineDiffer {
    /// 吸収する、変わった箇所の間の変わっていない部分の長さ（文字数）の上限
    static let absorbedGap = 2

    /// - Parameters:
    ///   - old: 旧側の行の文字列（改行を含まない）
    ///   - new: 新側の行の文字列（改行を含まない）
    /// - Throws: キャンセルされたら `CancellationError`
    @concurrent
    public static func diff(
        old: [String], new: [String], options: InlineDiffOptions = InlineDiffOptions()
    ) async throws -> InlineDiff {
        var budget = DiffBudget(isExpired: nil)
        try budget.check()
        // 番号 0 は行の間の改行のトークン。行の文字列のトークンとは一致しない
        let lineBreak: Int32 = 0
        var table: [Substring: Int32] = [:]
        var distinct: Int32 = 1
        func id(for text: Substring) -> Int32 {
            if let id = table[text] { return id }
            defer { distinct += 1 }
            table[text] = distinct
            return distinct
        }

        /// 片側の行のトークンと、比べる番号の列
        struct Side {
            var tokens: [[InlineToken]] = []
            var isTooLong: [Bool] = []
            var sequence: [Int32] = []
            /// 列の位置ごとの（行、行の中のトークンの位置）。改行のトークンは nil
            var positions: [(line: Int, token: Int)?] = []
        }
        func makeSide(_ lines: [String]) throws -> Side {
            var side = Side()
            for (lineIndex, line) in lines.enumerated() {
                if lineIndex > 0 {
                    side.sequence.append(lineBreak)
                    side.positions.append(nil)
                }
                if line.utf16.count > options.maximumLineLength {
                    // 長すぎる行は、何とも一致しない 1 つのトークンにする
                    side.tokens.append([])
                    side.isTooLong.append(true)
                    side.sequence.append(distinct)
                    distinct += 1
                    side.positions.append(nil)
                    continue
                }
                let tokens = InlineTokenizer.tokens(in: line, granularity: options.granularity)
                try budget.spend(1 + tokens.count)
                for (tokenIndex, token) in tokens.enumerated() {
                    side.sequence.append(id(for: line[token.text]))
                    side.positions.append((lineIndex, tokenIndex))
                }
                side.tokens.append(tokens)
                side.isTooLong.append(false)
            }
            return side
        }
        let oldSide = try makeSide(old)
        let newSide = try makeSide(new)

        var engine = DiffEngine(
            old: oldSide.sequence, new: newSide.sequence, distinctCount: Int(distinct),
            budget: budget, costLimit: LineDiffOptions.defaultMyersCostLimit)
        try engine.compareWithMyers(engine.wholeRegion)

        var oldMatched = [Bool](repeating: false, count: oldSide.sequence.count)
        var newMatched = [Bool](repeating: false, count: newSide.sequence.count)
        for run in engine.runs {
            for offset in 0..<run.count {
                oldMatched[run.old + offset] = true
                newMatched[run.new + offset] = true
            }
        }
        try Task.checkCancellation()
        return InlineDiff(
            old: highlights(of: oldSide.tokens, isTooLong: oldSide.isTooLong, positions: oldSide.positions,
                            matched: oldMatched, options: options),
            new: highlights(of: newSide.tokens, isTooLong: newSide.isTooLong, positions: newSide.positions,
                            matched: newMatched, options: options))
    }

    /// 片側の行ごとの変わった箇所
    private static func highlights(
        of tokens: [[InlineToken]], isTooLong: [Bool], positions: [(line: Int, token: Int)?],
        matched: [Bool], options: InlineDiffOptions
    ) -> [[Range<Int>]?] {
        // 行ごと、トークンごとの変わったかどうか
        var changed = tokens.map { [Bool](repeating: false, count: $0.count) }
        for (position, place) in positions.enumerated() {
            if let place, !matched[position] {
                changed[place.line][place.token] = true
            }
        }

        return tokens.indices.map { line -> [Range<Int>]? in
            if isTooLong[line] { return nil }
            let lineTokens = tokens[line]
            var lineChanged = changed[line]

            // 類似度（吸収の前）: 空白以外の文字のうち変わっていない割合
            var total = 0, unchanged = 0
            for (index, token) in lineTokens.enumerated() {
                total += token.nonWhitespaceCount
                if !lineChanged[index] { unchanged += token.nonWhitespaceCount }
            }
            if total == 0 {
                if lineChanged.contains(true) { return nil }
            } else if Double(unchanged) / Double(total) < options.similarityThreshold {
                return nil
            }

            // 吸収: 変わった箇所の間の、短い変わっていない部分
            var index = 0
            var lastChanged: Int?
            while index < lineTokens.count {
                if lineChanged[index] {
                    if let last = lastChanged, last + 1 < index {
                        let gap = lineTokens[(last + 1)..<index].reduce(0) { $0 + $1.characterCount }
                        if gap <= absorbedGap {
                            for absorbed in (last + 1)..<index { lineChanged[absorbed] = true }
                        }
                    }
                    lastChanged = index
                }
                index += 1
            }

            // 隣り合う変わったトークンを 1 つの範囲にまとめる
            var ranges: [Range<Int>] = []
            for (index, token) in lineTokens.enumerated() where lineChanged[index] {
                if let last = ranges.last, last.upperBound == token.utf16.lowerBound {
                    ranges[ranges.count - 1] = last.lowerBound..<token.utf16.upperBound
                } else {
                    ranges.append(token.utf16)
                }
            }
            return ranges
        }
    }
}
