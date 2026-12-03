import Foundation
import SyntaxKit
import Testing

/// パースとハイライトのクエリの性能（設計書 10.3、仕様 10.6）。
///
/// `MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests` で動かす。
/// 上限は仕様 10.6 の計測値（Swift の文法、実機）の 3 倍にする。計測値は 1 回の試作での値で、
/// 計測する機械と文書の中身で変わるので、倍率で余裕を持たせる。ミリ秒を下回る計測は揺れが大きいので、
/// 上限を 2 ミリ秒より小さくしない。各計測は 5 回の中央値で比べる。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
struct SyntaxPerformanceTests {
    /// 仕様 10.6 の計測値（ミリ秒）
    struct Reference {
        var parse: Double
        var fullQuery: Double
        var rangeQuery: Double
        var reparse: Double
    }

    static let references: [Int: Reference] = [
        10_000: Reference(parse: 26, fullQuery: 41, rangeQuery: 0.3, reparse: 1.1),
        100_000: Reference(parse: 273, fullQuery: 406, rangeQuery: 0.3, reparse: 14),
    ]
    static let factor = 3.0
    static let minimumLimit = 2.0

    private let highlighter = SyntaxHighlighter()

    @Test(arguments: [10_000, 100_000])
    func parseAndQuerySwift(lineCount: Int) async throws {
        let reference = try #require(Self.references[lineCount])
        let text = Self.swiftSource(lineCount: lineCount)

        let parse = try await median { _ = try await highlighter.parse(text, language: .swift) }
        let tree = try await highlighter.parse(text, language: .swift)
        let fullQuery = try await median { _ = try await highlighter.highlights(tree, in: 0..<tree.utf16Length) }

        // 文書の中ほどの 60 行
        let lines = (text as NSString)
        var lineStart = 0
        for _ in 0..<(lineCount / 2) {
            lineStart = NSMaxRange(lines.lineRange(for: NSRange(location: lineStart, length: 0)))
        }
        var lineEnd = lineStart
        for _ in 0..<60 {
            lineEnd = NSMaxRange(lines.lineRange(for: NSRange(location: lineEnd, length: 0)))
        }
        let rangeQuery = try await median { _ = try await highlighter.highlights(tree, in: lineStart..<lineEnd) }

        // 文書の中ほどに 1 文字入れる
        let insertion = lineStart + 4
        var units = Array(text.utf16)
        units.insert(UInt16(UInt8(ascii: "x")), at: insertion)
        let newText = String(decoding: units, as: UTF16.self)
        let edit = TextEdit(range: insertion..<insertion, replacementLength: 1)
        let reparse = try await median { _ = try await highlighter.reparse(tree, edit: edit, newText: newText) }

        print("""
            SyntaxPerformanceTests \(lineCount) lines (\(tree.utf16Length) UTF-16 units): \
            parse \(format(parse)) ms (ref \(reference.parse)), \
            full query \(format(fullQuery)) ms (ref \(reference.fullQuery)), \
            60-line query \(format(rangeQuery)) ms (ref \(reference.rangeQuery)), \
            reparse after 1 char \(format(reparse)) ms (ref \(reference.reparse))
            """)
        #expect(parse <= limit(reference.parse))
        #expect(fullQuery <= limit(reference.fullQuery))
        #expect(rangeQuery <= limit(reference.rangeQuery))
        #expect(reparse <= limit(reference.reparse))
    }

    // MARK: - 補助

    private func limit(_ reference: Double) -> Double {
        max(reference * Self.factor, Self.minimumLimit)
    }

    private func format(_ milliseconds: Double) -> String {
        String(format: "%.2f", milliseconds)
    }

    /// 5 回測った中央値（ミリ秒）
    private func median(_ body: () async throws -> Void) async throws -> Double {
        let clock = ContinuousClock()
        var samples: [Double] = []
        for _ in 0..<5 {
            let start = clock.now
            try await body()
            let elapsed = clock.now - start
            samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
        }
        return samples.sorted()[samples.count / 2]
    }

    /// 普通の Swift のコードを繰り返して、`lineCount` 行の文書を作る。
    static func swiftSource(lineCount: Int) -> String {
        let block = """
            /// A sample type used to measure the highlighter.
            @MainActor
            final class Sample<Element: Hashable>: CustomStringConvertible {
                private var items: [Element] = []
                let name: String

                init(name: String) {
                    self.name = name
                }

                // Adds an item unless it is already present.
                func add(_ item: Element) -> Bool {
                    guard !items.contains(item) else { return false }
                    items.append(item)
                    return true
                }

                var description: String {
                    "Sample(\\(name), count: \\(items.count), ratio: \\(Double(items.count) / 3.5))"
                }

                static func make(_ values: [Element]) -> Sample {
                    let sample = Sample(name: "made")
                    for value in values where sample.add(value) {
                        print("added", value)
                    }
                    return sample
                }
            }

            """
        let blockLines = block.split(separator: "\n", omittingEmptySubsequences: false).count - 1
        var text = String(repeating: block, count: lineCount / blockLines)
        let remaining = lineCount - (lineCount / blockLines) * blockLines
        text += String(repeating: "let value = 1\n", count: remaining)
        return text
    }
}
