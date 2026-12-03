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
