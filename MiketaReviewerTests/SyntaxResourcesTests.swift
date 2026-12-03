import SyntaxKit
import Testing

/// 文法のクエリ（MiketaGrammars のリソース）が、アプリに同梱した場所から読める（設計書 1.1、8.3）。
struct SyntaxResourcesTests {
    @Test(arguments: LanguageRegistry.languages)
    func highlightQueryLoadsInTheApp(language: LanguageID) throws {
        let report = try LanguageRegistry.validateHighlightQuery(for: language)
        #expect(report.isClean)
    }

    @Test func highlightsInTheApp() async throws {
        let highlighter = SyntaxHighlighter()
        let tree = try await highlighter.parse("let x = 1", language: .swift)
        let runs = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)
        #expect(runs.first == HighlightRun(range: 0..<3, kind: .keyword))
    }
}
