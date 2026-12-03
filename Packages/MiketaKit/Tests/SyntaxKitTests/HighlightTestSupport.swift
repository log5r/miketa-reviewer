import Foundation
@testable import SyntaxKit
import Testing

/// ハイライトのテストの補助
enum HighlightTestSupport {
    /// `substring` の範囲（UTF-16）。`after` を渡すと、その後ろで最初に現れたもの
    static func range(of substring: String, in text: String, after context: String? = nil) -> Range<Int>? {
        let string = text as NSString
        var searchStart = 0
        if let context {
            let found = string.range(of: context)
            guard found.location != NSNotFound else { return nil }
            searchStart = found.location + found.length
        }
        let found = string.range(
            of: substring, range: NSRange(location: searchStart, length: string.length - searchStart)
        )
        return found.location == NSNotFound ? nil : found.location..<(found.location + found.length)
    }

    static func run(containing substring: String, in text: String, runs: [HighlightRun]) -> HighlightRun? {
        guard let target = range(of: substring, in: text) else { return nil }
        return runs.first { $0.range.contains(target.lowerBound) }
    }

    /// `substring` の全体が 1 つの種別で塗られていれば、その種別。塗られていないか、種別が混ざっていれば nil
    static func kind(
        of substring: String, in text: String, after context: String? = nil, runs: [HighlightRun],
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> TokenKind? {
        guard let target = range(of: substring, in: text, after: context) else {
            Issue.record("\(substring) not found", sourceLocation: sourceLocation)
            return nil
        }
        let covering = runs.filter { $0.range.overlaps(target) }
        guard let first = covering.first, let last = covering.last,
              covering.allSatisfy({ $0.kind == first.kind }),
              first.range.lowerBound <= target.lowerBound,
              last.range.upperBound >= target.upperBound
        else { return nil }
        return first.kind
    }

    /// 結果が位置の順で重ならず、`range` の外を含まず、隣り合う同じ種別の区間がつながっている
    static func assertWellFormed(
        _ runs: [HighlightRun], in range: Range<Int>, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for run in runs {
            #expect(!run.range.isEmpty, sourceLocation: sourceLocation)
            #expect(range.lowerBound <= run.range.lowerBound && run.range.upperBound <= range.upperBound,
                    sourceLocation: sourceLocation)
        }
        for (previous, next) in zip(runs, runs.dropFirst()) {
            #expect(previous.range.upperBound <= next.range.lowerBound, sourceLocation: sourceLocation)
            if previous.range.upperBound == next.range.lowerBound {
                #expect(previous.kind != next.kind, sourceLocation: sourceLocation)
            }
        }
    }

    static func clip(_ runs: [HighlightRun], to range: Range<Int>) -> [HighlightRun] {
        runs.compactMap { run in
            let clipped = run.range.clamped(to: range)
            return clipped.isEmpty ? nil : HighlightRun(range: clipped, kind: run.kind)
        }
    }

    /// 文字（書記素）の境界の位置（UTF-16）
    static func characterBoundaries(of text: String) -> [Int] {
        var boundaries = [0]
        var offset = 0
        for character in text {
            offset += character.utf16.count
            boundaries.append(offset)
        }
        return boundaries
    }
}
