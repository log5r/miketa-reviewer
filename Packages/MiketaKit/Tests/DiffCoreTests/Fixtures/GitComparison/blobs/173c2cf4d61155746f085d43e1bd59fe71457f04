@testable import SyntaxKit
import Testing

struct LanguageRegistryTests {
    @Test func listsImportedLanguages() {
        #expect(LanguageRegistry.languages == [.swift, .json])
    }

    @Test(arguments: [
        ("main.swift", LanguageID.swift),
        ("Main.SWIFT", .swift),
        ("Package.swift", .swift),
        ("data.json", .json),
        ("DATA.Json", .json),
        ("tsconfig.jsonc", .json),
        ("Localizable.xcstrings", .json),
        ("Package.resolved", .json),
        (".json", .json),
    ])
    func detectsLanguage(fileName: String, expected: LanguageID) {
        #expect(LanguageRegistry.language(forFileName: fileName) == expected)
    }

    @Test(arguments: ["README", "Makefile", "notes.txt", "a.swift.orig", "package.resolved", "swift", "file.", ""])
    func returnsNilForUnknownFiles(fileName: String) {
        #expect(LanguageRegistry.language(forFileName: fileName) == nil)
    }

    /// 取り込んだクエリに、対応表にないキャプチャ名や評価しない述語が残っていない（T18 でも同じ検査を通す）。
    @Test(arguments: LanguageRegistry.languages)
    func highlightQueryIsClean(language: LanguageID) throws {
        let report = try LanguageRegistry.validateHighlightQuery(for: language)
        #expect(report.unknownCaptureNames.isEmpty, "\(language): \(report.unknownCaptureNames)")
        #expect(report.unsupportedPredicates.isEmpty, "\(language): \(report.unsupportedPredicates)")
    }

    @Test func throwsForUnsupportedLanguage() {
        #expect(throws: SyntaxError.unsupportedLanguage(LanguageID(rawValue: "cobol"))) {
            try LanguageRegistry.validateHighlightQuery(for: LanguageID(rawValue: "cobol"))
        }
    }
}
