import Foundation
import Testing

/// 文字列のカタログの点検（T77。NFR-10、設計書 8.2）。
///
/// アプリのソースの `String(localized: "…")` の文字列と、`Localizable.xcstrings` のキーを突き合わせ、
/// すべてに日本語の訳があることを確かめる。カタログは Xcode がビルドのときに書き足すが、訳の抜けと、
/// 使わなくなったキーの残りはビルドでは止まらないので、ここで止める。ソースはリポジトリから読む（`#filePath`）
struct LocalizationCatalogTests {
    private static let repositoryRoot = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let appSources = repositoryRoot.appending(path: "MiketaReviewer", directoryHint: .isDirectory)

    /// 書式の指定（`%@`、`%lld`、`%1$@` など）と、Swift の文字列の補間を、同じ印に置き換えて比べる
    private static let placeholder = "\u{2022}"
    private static var formatSpecifier: Regex<Substring> { #/%(?:\d+\$)?(?:@|lld|ld|d|lf|f|llu|lu|u)/# }

    // MARK: - カタログ

    private struct Entry {
        var key: String
        /// 元の文字列。キーが識別子（`operation-banner.message` など）なら英語の値、ほかはキーそのもの
        var source: String
        var shouldTranslate: Bool
        var extractionState: String?
        /// 日本語の訳。複数形などの変化があれば、そのすべて
        var japanese: [(state: String?, value: String)]
    }

    private static func loadCatalog(_ name: String) throws -> [Entry] {
        let url = appSources.appending(path: name)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(root["sourceLanguage"] as? String == "en")
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        return strings.map { key, value in
            let localizations = value["localizations"] as? [String: Any]
            let ja = localizations?["ja"] as? [String: Any]
            let english = ((localizations?["en"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            return Entry(
                key: key,
                source: english ?? key,
                shouldTranslate: value["shouldTranslate"] as? Bool ?? true,
                extractionState: value["extractionState"] as? String,
                japanese: ja.map(stringUnits(in:)) ?? []
            )
        }
    }

    /// `stringUnit` と、`variations`（複数形、機器）の下の `stringUnit` をすべて集める
    private static func stringUnits(in localization: [String: Any]) -> [(state: String?, value: String)] {
        var units: [(String?, String)] = []
        if let unit = localization["stringUnit"] as? [String: Any] {
            units.append((unit["state"] as? String, unit["value"] as? String ?? ""))
        }
        if let variations = localization["variations"] as? [String: [String: [String: Any]]] {
            for cases in variations.values {
                for variation in cases.values {
                    units += stringUnits(in: variation)
                }
            }
        }
        return units
    }

    private static func normalizedKey(_ key: String) -> String {
        key.replacing(formatSpecifier) { _ in placeholder }.replacing("%%", with: "%")
    }

    private static func specifiers(in text: String) -> [String] {
        text.matches(of: formatSpecifier).map { match in
            // 位置の指定（`%1$@`）は除いて、種類だけを比べる
            String(match.output).replacing(#/^%\d+\$/#) { _ in "%" }
        }.sorted()
    }

    // MARK: - ソース

    /// アプリのソースの `String(localized: "…")` の文字列（補間は印に置き換える）と、見つけたファイル
    private static func localizedLiterals() throws -> [String: String] {
        let enumerator = try #require(FileManager.default.enumerator(at: appSources, includingPropertiesForKeys: nil))
        var literals: [String: String] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            for match in source.matches(of: #/String\(\s*localized:\s*"/#) {
                var index = source.index(before: match.range.upperBound)
                let literal = try parseLiteral(source, at: &index)
                literals[literal] = literals[literal] ?? url.lastPathComponent
            }
        }
        return literals
    }

    /// `index` の `"` から始まる 1 行の文字列リテラルを読み、閉じる `"` の次へ進める。補間 `\(…)` は印にする
    private static func parseLiteral(_ source: String, at index: inout String.Index) throws -> String {
        try #require(source[index] == "\"" && !source[index...].hasPrefix("\"\"\""), "1 行の文字列リテラルだけを読む")
        index = source.index(after: index)
        var text = ""
        while index < source.endIndex {
            let character = source[index]
            if character == "\"" {
                index = source.index(after: index)
                return text
            }
            guard character == "\\" else {
                text.append(character)
                index = source.index(after: index)
                continue
            }
            let escaped = source[source.index(after: index)]
            index = source.index(index, offsetBy: 2)
            switch escaped {
            case "(":
                try skipInterpolation(source, at: &index)
                text += placeholder
            case "n": text += "\n"
            case "t": text += "\t"
            default: text.append(escaped)
            }
        }
        throw LiteralError.unterminated
    }

    /// 補間の中身を読み飛ばす（入れ子の括弧と、中の文字列リテラルを含む）
    private static func skipInterpolation(_ source: String, at index: inout String.Index) throws {
        var depth = 1
        while index < source.endIndex {
            switch source[index] {
            case "(":
                depth += 1
            case ")":
                depth -= 1
                if depth == 0 {
                    index = source.index(after: index)
                    return
                }
            case "\"":
                _ = try parseLiteral(source, at: &index)
                continue
            default:
                break
            }
            index = source.index(after: index)
        }
        throw LiteralError.unterminated
    }

    private enum LiteralError: Error {
        case unterminated
    }

    // MARK: - テスト

    /// すべての文字列に日本語の訳があり、訳し終えた状態で、空でない
    @Test(arguments: ["Localizable.xcstrings", "InfoPlist.xcstrings"])
    func everyStringIsTranslatedIntoJapanese(catalog: String) throws {
        let entries = try Self.loadCatalog(catalog)
        #expect(!entries.isEmpty)
        let untranslated = entries.filter(\.shouldTranslate).filter { entry in
            entry.japanese.isEmpty || entry.japanese.contains { $0.state != "translated" || $0.value.isEmpty }
        }.map(\.key)
        #expect(untranslated.isEmpty, "\(untranslated.sorted())")
    }

    /// 訳は元の文字列と同じ書式の指定を持つ（数や種類が違うと、実行時に値を読み違える）
    @Test func translationsKeepTheFormatSpecifiers() throws {
        let mismatched = try Self.loadCatalog("Localizable.xcstrings").filter { entry in
            let expected = Self.specifiers(in: entry.source)
            // 複数形の変化は、数を言葉にして書式の指定を省くことがある（「1 個」など）ので、多すぎないことだけを見る
            return entry.japanese.count == 1
                ? Self.specifiers(in: entry.japanese[0].value) != expected
                : entry.japanese.contains { !Set(Self.specifiers(in: $0.value)).isSubset(of: Set(expected)) }
        }.map(\.key)
        #expect(mismatched.isEmpty, "\(mismatched.sorted())")
    }

    /// ソースの文字列はすべてカタログにあり、カタログに使わなくなったキーが残っていない
    @Test func catalogMatchesTheSources() throws {
        let entries = try Self.loadCatalog("Localizable.xcstrings")
        let literals = try Self.localizedLiterals()
        #expect(literals.count > 500)
        let keys = Set(entries.map { Self.normalizedKey($0.key) })
        let missing = literals.filter { !keys.contains($0.key) }.map { "\($0.value): \($0.key)" }
        #expect(missing.isEmpty, "\(missing.sorted())")
        let unused = entries.filter { !literals.keys.contains(Self.normalizedKey($0.key)) }.map(\.key)
        #expect(unused.isEmpty, "\(unused.sorted())")
        let stale = entries.filter { $0.extractionState == "stale" }.map(\.key)
        #expect(stale.isEmpty, "\(stale.sorted())")
    }

    /// 読み方の見本: 補間、エスケープ、入れ子の括弧と文字列
    @Test func literalParsingHandlesInterpolationAndEscapes() throws {
        let source = #"x String(localized: "Open “\(name(of: item, "a)b"))” in \(count) tabs\n\"ok\"", comment: "c")"#
        var index = try #require(source.firstIndex(of: "\""))
        #expect(try Self.parseLiteral(source, at: &index) == "Open “\(Self.placeholder)” in \(Self.placeholder) tabs\n\"ok\"")
        #expect(Self.normalizedKey("Open “%@” in %lld tabs, 100%%") == "Open “\(Self.placeholder)” in \(Self.placeholder) tabs, 100%")
        #expect(Self.specifiers(in: "%2$@ and %1$lld") == ["%@", "%lld"])
    }
}
