import DiffCore
import Foundation
import Testing

/// 行内差分の計算時間（設計書 8.2、10.3、仕様 10.4、T28）。
///
/// `MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests` で動かす。
/// 分割の上限は仕様 10.4 の試作の値の 3 倍にする。比較は仕様に計測値がないので、T28 でこのテストを
/// 単独で動かした値（Apple Silicon の開発機、5 回の中央値）の約 3 倍を上限にする（設計書 10.3）。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
struct InlineDiffPerformanceTests {
    /// 1 万行のコード風の行（改行を含まない）
    static func codeLines(seed: UInt64) -> [String] {
        var random = SeededRandomNumberGenerator(seed: seed)
        return (0..<10_000).map { _ in String(DiffPerformanceTests.Data.codeLine(using: &random).dropLast()) }
    }

    @Test func tokenizeTenThousandLines() async throws {
        let lines = Self.codeLines(seed: 2028)
        var count = 0
        let elapsed = try await medianMilliseconds {
            count = 0
            for line in lines {
                count += InlineTokenizer.tokenRanges(in: line, granularity: .word).count
            }
        }
        let limit = 18.6 * 3
        print("InlineDiffPerformanceTests 分割 1 万行: \(twoDecimals(elapsed)) ms (limit \(twoDecimals(limit)) ms, tokens \(count))")
        #expect(elapsed <= limit)
    }

    enum Block: String, CaseIterable, CustomTestStringConvertible {
        case changed = "1 万行・30% の行で単語を変更"
        case unrelated = "1 万行・無関係な行"

        var testDescription: String { rawValue }

        /// 上限（ミリ秒）。T28 の計測値は、変更が単語 46・文字 163、無関係が単語 360・文字 793
        func limit(_ granularity: InlineGranularity) -> Double {
            switch (self, granularity) {
            case (.changed, .word): 150
            case (.changed, .character): 500
            case (.unrelated, .word): 1_100
            case (.unrelated, .character): 2_400
            }
        }

        func make() -> ([String], [String]) {
            let old = InlineDiffPerformanceTests.codeLines(seed: 2028)
            switch self {
            case .changed:
                var random = SeededRandomNumberGenerator(seed: 2029)
                let new = old.map { line in
                    Int.random(in: 0..<10, using: &random) < 3 ? line.replacingOccurrences(of: "name", with: "item") : line
                }
                return (old, new)
            case .unrelated:
                return (old, InlineDiffPerformanceTests.codeLines(seed: 2031))
            }
        }
    }

    @Test(arguments: Block.allCases, InlineGranularity.allCases)
    func compareTenThousandLineBlock(block: Block, granularity: InlineGranularity) async throws {
        let (old, new) = block.make()
        let options = InlineDiffOptions(granularity: granularity)
        var result: InlineDiff?
        let elapsed = try await medianMilliseconds {
            result = try await InlineDiffer.diff(old: old, new: new, options: options)
        }
        let limit = block.limit(granularity)
        let diff = try #require(result)
        print("""
            InlineDiffPerformanceTests 比較 \(block.rawValue) \(granularity): \(twoDecimals(elapsed)) ms \
            (limit \(twoDecimals(limit)) ms, highlighted lines \(diff.new.filter { $0?.isEmpty == false }.count))
            """)
        #expect(elapsed <= limit)
    }

    @Test func longestLine() async throws {
        // 上限の長さで、互いに無関係な 2 行を文字単位で比べる（最悪の 1 行）
        let length = InlineDiffOptions.defaultMaximumLineLength
        var random = SeededRandomNumberGenerator(seed: 2030)
        let alphabet = Array("abcdefghij(),. ")
        func line() -> String { String((0..<length).map { _ in alphabet.randomElement(using: &random)! }) }
        let old = [line()], new = [line()]
        let options = InlineDiffOptions(granularity: .character)
        let elapsed = try await medianMilliseconds {
            _ = try await InlineDiffer.diff(old: old, new: new, options: options)
        }
        // T28 の計測値 3.9 ミリ秒の約 3 倍
        let limit = 12.0
        print("InlineDiffPerformanceTests 上限の長さの 1 行: \(twoDecimals(elapsed)) ms (limit \(twoDecimals(limit)) ms)")
        #expect(elapsed <= limit)
    }
}
