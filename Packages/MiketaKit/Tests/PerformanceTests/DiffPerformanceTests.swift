import DiffCore
import Foundation
import Testing

/// 行差分の計算時間（設計書 10.3、仕様 10.4、NFR-02）。
///
/// `MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests` で動かす。
/// データは仕様 10.4 の表の 4 つで、上限は表の試作の値（実機、1 回の計測）の 3 倍にする。
/// データは種を固定して作るコード風の行で、試作のデータとは同じでない。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
struct DiffPerformanceTests {
    enum Data: String, CaseIterable, CustomTestStringConvertible {
        case tenThousandChanged = "1 万行・30% 変更"
        case hundredThousandChanged = "10 万行・30% 変更"
        case hundredThousandUnrelated = "10 万行・無関係なコード"
        case hundredThousandUnique = "10 万行・全行が一意"

        var testDescription: String { rawValue }

        /// 仕様 10.4 の試作の値（ミリ秒）
        func reference(_ algorithm: DiffAlgorithm) -> Double {
            switch (self, algorithm) {
            case (.tenThousandChanged, .histogram): 8.3
            case (.tenThousandChanged, .myers): 2.0
            case (.hundredThousandChanged, .histogram): 122
            case (.hundredThousandChanged, .myers): 40
            case (.hundredThousandUnrelated, .histogram): 80
            case (.hundredThousandUnrelated, .myers): 229
            case (.hundredThousandUnique, .histogram): 12.9
            case (.hundredThousandUnique, .myers): 4.0
            }
        }

        func make() -> (DiffText, DiffText) {
            var random = SeededRandomNumberGenerator(seed: 2026)
            switch self {
            case .tenThousandChanged: return Self.changed(lineCount: 10_000, using: &random)
            case .hundredThousandChanged: return Self.changed(lineCount: 100_000, using: &random)
            case .hundredThousandUnrelated:
                let old = (0..<100_000).map { _ in Self.codeLine(using: &random) }
                let new = (0..<100_000).map { _ in Self.codeLine(using: &random) }
                return (DiffText(old.joined()), DiffText(new.joined()))
            case .hundredThousandUnique:
                let old = (0..<100_000).map { "let old\($0) = value(\($0))\n" }
                let new = (0..<100_000).map { "let new\($0) = value(\($0))\n" }
                return (DiffText(old.joined()), DiffText(new.joined()))
            }
        }

        /// コード風の 1 行。構造の行（閉じ括弧、空行など）は何度も現れ、ほかの行はほとんど一意になる
        static func codeLine(using random: inout SeededRandomNumberGenerator) -> String {
            let name = "name\(Int.random(in: 0..<2_000, using: &random))"
            switch Int.random(in: 0..<10, using: &random) {
            case 0: return "}\n"
            case 1: return "\n"
            case 2: return "    return \(name)\n"
            case 3: return "func \(name)() {\n"
            default:
                let other = "name\(Int.random(in: 0..<2_000, using: &random))"
                return "    let \(name) = \(other)(\(Int.random(in: 0..<1_000, using: &random)))\n"
            }
        }

        /// 行の約 30% を、1〜10 行のまとまりで置き換え・挿入・削除した組
        static func changed(lineCount: Int, using random: inout SeededRandomNumberGenerator) -> (DiffText, DiffText) {
            let old = (0..<lineCount).map { _ in codeLine(using: &random) }
            var new: [String] = []
            new.reserveCapacity(lineCount)
            var position = 0
            while position < old.count {
                if Int.random(in: 0..<100, using: &random) < 6 {
                    let length = Int.random(in: 1...10, using: &random)
                    switch Int.random(in: 0..<3, using: &random) {
                    case 0:
                        new.append(contentsOf: (0..<length).map { _ in codeLine(using: &random) })
                        position += length
                    case 1:
                        new.append(contentsOf: (0..<length).map { _ in codeLine(using: &random) })
                    default:
                        position += length
                    }
                } else {
                    new.append(old[position])
                    position += 1
                }
            }
            return (DiffText(old.joined()), DiffText(new.joined()))
        }
    }

    static let factor = 3.0
    static let minimumLimit = 2.0

    @Test(arguments: Data.allCases, DiffAlgorithm.allCases)
    func lineDiff(data: Data, algorithm: DiffAlgorithm) async throws {
        let (old, new) = data.make()
        let options = LineDiffOptions(algorithm: algorithm)
        var result: LineDiff?
        let elapsed = try await medianMilliseconds {
            result = try await LineDiffer.diff(from: old, to: new, options: options)
        }
        let limit = max(data.reference(algorithm) * Self.factor, Self.minimumLimit)
        let diff = try #require(result)
        print("""
            DiffPerformanceTests \(data.rawValue) \(algorithm): \(twoDecimals(elapsed)) ms \
            (limit \(twoDecimals(limit)) ms, changed lines \(diff.changedLineCount), \
            approximation \(diff.approximation.map { "\($0)" } ?? "none"))
            """)
        #expect(diff.approximation != .timedOut)
        #expect(elapsed <= limit)
    }
}

private extension LineDiff {
    var changedLineCount: Int {
        changes.reduce(0) { $0 + $1.old.count + $1.new.count }
    }
}

/// 行モデルの組み立ての時間（設計書 8.2、10.3、NFR-02、T29）。
///
/// 展開のクリックと表示の切り替えのたびにメインアクターで組み立て直すので、1 万行は 60 Hz の 1 フレーム
/// （16 ミリ秒）の半分の 8 ミリ秒を上限にする。10 万行はその 10 倍の 80 ミリ秒にする（設計書 10.3）。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
struct DiffRowPerformanceTests {
    enum Data: String, CaseIterable, CustomTestStringConvertible {
        case tenThousand = "1 万行・30% 変更"
        case hundredThousand = "10 万行・30% 変更"

        var testDescription: String { rawValue }

        var limit: Double {
            switch self {
            case .tenThousand: 8
            case .hundredThousand: 80
            }
        }

        func make() -> (DiffText, DiffText) {
            var random = SeededRandomNumberGenerator(seed: 2026)
            switch self {
            case .tenThousand: return DiffPerformanceTests.Data.changed(lineCount: 10_000, using: &random)
            case .hundredThousand: return DiffPerformanceTests.Data.changed(lineCount: 100_000, using: &random)
            }
        }
    }

    /// 文脈 3 行と、すべて展開した場合（行の数が最も多い）
    enum Folding: String, CaseIterable, CustomTestStringConvertible {
        case context = "文脈 3 行"
        case expanded = "すべて展開"

        var testDescription: String { rawValue }
    }

    @Test(arguments: Data.allCases, Folding.allCases)
    func buildRows(data: Data, folding: Folding) async throws {
        let (old, new) = data.make()
        let diff = FileDiff(old: old, new: new, lines: try await LineDiffer.diff(from: old, to: new))
        var expansions = DiffExpansions()
        if folding == .expanded {
            for row in DiffRowBuilder.rows(for: diff, layout: .inline, context: 3).rows {
                if case .collapsed(let gap) = row { expansions.expand(gap, .all) }
            }
        }
        for layout in DiffLayout.allCases {
            var count = 0
            let elapsed = try await medianMilliseconds {
                count = DiffRowBuilder.rows(for: diff, layout: layout, context: 3, expansions: expansions).rows.count
            }
            print("""
                DiffRowPerformanceTests \(data.rawValue) \(folding.rawValue) \(layout): \(twoDecimals(elapsed)) ms \
                (limit \(twoDecimals(data.limit)) ms, rows \(count))
                """)
            #expect(elapsed <= data.limit)
        }
    }
}
