import Foundation
import MiketaGrammars
@testable import SyntaxKit
import SwiftTreeSitter
import Testing

struct LanguageRegistryTests {
    @Test func listsImportedLanguages() {
        #expect(LanguageRegistry.languages == [
            .swift, .json, .c, .cpp, .objectiveC, .python, .javaScript, .typeScript, .tsx, .yaml, .toml,
            .markdown, .bash, .go, .rust, .html, .css,
        ])
    }

    /// 取り込んだ文法（scripts/grammars.lock）は、どれも 1 つの言語として登録されている
    @Test func registersEveryImportedGrammar() {
        let grammars = LanguageRegistry.definitions.map(\.grammar)
        #expect(grammars.count == Set(grammars).count)
        #expect(Set(grammars) == Set(Grammar.allCases))
        // 言語の ID は固定ファイルの id と同じ
        for definition in LanguageRegistry.definitions {
            #expect(definition.id.rawValue == definition.grammar.rawValue)
        }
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
        ("main.c", .c),
        ("main.cpp", .cpp),
        ("util.cc", .cpp),
        ("util.cxx", .cpp),
        ("vector.hpp", .cpp),
        ("Greeter.m", .objectiveC),
        ("Greeter.h", .objectiveC),
        ("Bridge.mm", .objectiveC),
        ("script.py", .python),
        ("stubs.pyi", .python),
        ("index.js", .javaScript),
        ("module.mjs", .javaScript),
        ("config.cjs", .javaScript),
        ("App.jsx", .javaScript),
        ("index.ts", .typeScript),
        ("types.d.ts", .typeScript),
        ("module.mts", .typeScript),
        ("App.tsx", .tsx),
        ("config.yaml", .yaml),
        ("ci.yml", .yaml),
        ("Cargo.toml", .toml),
        ("Cargo.lock", .toml),
        ("Pipfile", .toml),
        ("README.md", .markdown),
        ("notes.markdown", .markdown),
        ("build.sh", .bash),
        ("setup.bash", .bash),
        ("env.zsh", .bash),
        (".zshrc", .bash),
        (".bashrc", .bash),
        ("main.go", .go),
        ("lib.rs", .rust),
        ("index.html", .html),
        ("page.htm", .html),
        ("style.css", .css),
    ])
    func detectsLanguage(fileName: String, expected: LanguageID) {
        #expect(LanguageRegistry.language(forFileName: fileName) == expected)
    }

    @Test(arguments: [
        "README", "Makefile", "notes.txt", "a.swift.orig", "package.resolved", "swift", "file.", "",
        "cargo.lock", "go.mod", "style.scss", ".zshrc.bak",
    ])
    func returnsNilForUnknownFiles(fileName: String) {
        #expect(LanguageRegistry.language(forFileName: fileName) == nil)
    }

    /// 取り込んだクエリに、対応表にないキャプチャ名や評価しない述語が残っていない。
    @Test(arguments: LanguageRegistry.languages)
    func highlightQueryIsClean(language: LanguageID) throws {
        let report = try LanguageRegistry.validateHighlightQuery(for: language)
        #expect(report.unknownCaptureNames.isEmpty, "\(language): \(report.unknownCaptureNames)")
        #expect(report.unsupportedPredicates.isEmpty, "\(language): \(report.unsupportedPredicates)")
    }

    /// 検査は、nvim 固有の述語と指示、キャプチャどうしの比較、対応表にないキャプチャ名を見つける。
    @Test func reportFindsUnsupportedPredicatesAndUnknownCaptures() throws {
        let language = Language(language: Grammar.json.language)
        let source = """
            ((string) @string (#lua-match? @string "^%u"))
            ((number) @number (#set! priority 90))
            (pair key: (_) @_key value: (_) @property (#eq? @_key @property))
            ((string) @string (#not-eq? @string "x"))
            (null) @nonsense.capture
            """
        let query = try Query(language: language, data: Data(source.utf8))
        let report = LanguageRegistry.report(for: query)
        #expect(report.unsupportedPredicates == ["eq?", "lua-match?", "set!"])
        #expect(report.unknownCaptureNames == ["nonsense.capture"])
        #expect(!report.isClean)
    }

    @Test func throwsForUnsupportedLanguage() {
        #expect(throws: SyntaxError.unsupportedLanguage(LanguageID(rawValue: "cobol"))) {
            try LanguageRegistry.validateHighlightQuery(for: LanguageID(rawValue: "cobol"))
        }
    }
}
