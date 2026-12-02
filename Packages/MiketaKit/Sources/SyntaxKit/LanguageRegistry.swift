import Foundation
import MiketaGrammars
import SwiftTreeSitter
import Synchronization

/// 対応している言語の登録と、ファイル名からの判定（設計書 8.3）。
///
/// 言語を足すときは、`scripts/grammars.lock` と `Packages/MiketaGrammars` に文法を取り込み、
/// `definitions` に 1 行足す。文法とクエリは、最初に使うときに読み込んで、プロセスの中で使い回す。
public enum LanguageRegistry {
    /// 登録した言語の定義
    struct Definition: Sendable {
        var id: LanguageID
        var grammar: Grammar
        /// 拡張子（小文字、先頭の `.` なし。`d.ts` のように `.` を含んでよい）
        var fileExtensions: [String]
        /// ファイル名そのもの（大文字と小文字を区別する）
        var fileNames: [String]
        /// ハイライトのクエリの流儀
        var precedence: HighlightPrecedence
    }

    /// クエリの流儀は、文法に同梱のクエリでは言語ごとに確かめて決め、nvim-treesitter から取り込んだクエリ
    /// （`scripts/grammars.lock` の queries が `nvim-treesitter:` のもの）では `.lastPatternWins` にする。
    static let definitions: [Definition] = [
        Definition(id: .swift, grammar: .swift, fileExtensions: ["swift"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .json, grammar: .json, fileExtensions: ["json", "jsonc", "xcstrings"],
                   fileNames: ["Package.resolved"], precedence: .firstPatternWins),
        Definition(id: .c, grammar: .c, fileExtensions: ["c"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .cpp, grammar: .cpp,
                   fileExtensions: ["cpp", "cc", "cxx", "c++", "hpp", "hh", "hxx", "h++", "ipp", "inl"],
                   fileNames: [], precedence: .lastPatternWins),
        // .h は C、C++、Objective-C のどれもありうる。Objective-C の文法は C の文法を含むので、こちらにする
        Definition(id: .objectiveC, grammar: .objc, fileExtensions: ["m", "h", "mm"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .python, grammar: .python, fileExtensions: ["py", "pyi", "pyw"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .javaScript, grammar: .javascript, fileExtensions: ["js", "mjs", "cjs", "jsx"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .typeScript, grammar: .typescript, fileExtensions: ["ts", "mts", "cts"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .tsx, grammar: .tsx, fileExtensions: ["tsx"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .yaml, grammar: .yaml, fileExtensions: ["yaml", "yml"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .toml, grammar: .toml, fileExtensions: ["toml"], fileNames: ["Cargo.lock", "Pipfile"],
                   precedence: .lastPatternWins),
        Definition(id: .markdown, grammar: .markdown, fileExtensions: ["md", "markdown", "mdown", "mkd"],
                   fileNames: [], precedence: .lastPatternWins),
        Definition(id: .bash, grammar: .bash, fileExtensions: ["sh", "bash", "zsh"],
                   fileNames: [".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".profile",
                               ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout"],
                   precedence: .lastPatternWins),
        Definition(id: .go, grammar: .go, fileExtensions: ["go"], fileNames: [],
                   precedence: .firstPatternWins),
        Definition(id: .rust, grammar: .rust, fileExtensions: ["rs"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .html, grammar: .html, fileExtensions: ["html", "htm"], fileNames: [],
                   precedence: .lastPatternWins),
        Definition(id: .css, grammar: .css, fileExtensions: ["css"], fileNames: [],
                   precedence: .lastPatternWins),
    ]

    /// 対応している言語
    public static var languages: [LanguageID] {
        definitions.map(\.id)
    }

    /// ファイル名（パスの最後の要素）から言語を決める。決まらなければ nil。
    ///
    /// ファイル名そのものの登録を先に見て、次に拡張子を長いものから見る（`a.d.ts` は `d.ts`、`ts` の順）。
    /// 拡張子は大文字と小文字を区別しない。
    public static func language(forFileName fileName: String) -> LanguageID? {
        if let definition = definitions.first(where: { $0.fileNames.contains(fileName) }) {
            return definition.id
        }
        let lowercased = fileName.lowercased()
        var searchStart = lowercased.startIndex
        while let dot = lowercased[searchStart...].firstIndex(of: ".") {
            let fileExtension = String(lowercased[lowercased.index(after: dot)...])
            if !fileExtension.isEmpty,
               let definition = definitions.first(where: { $0.fileExtensions.contains(fileExtension) }) {
                return definition.id
            }
            searchStart = lowercased.index(after: dot)
        }
        return nil
    }

    // MARK: - 読み込み

    /// 読み込んだ言語。すべて Sendable で、読み込んだ後は変えない
    struct LoadedLanguage: Sendable {
        var id: LanguageID
        var language: Language
        var highlightQuery: Query
        /// キャプチャの添字ごとのトークン種別。塗らないキャプチャは nil
        var captureKinds: [TokenKind?]
        var precedence: HighlightPrecedence
    }

    private static let loadedLanguages = Mutex<[LanguageID: LoadedLanguage]>([:])

    static func definition(for id: LanguageID) throws -> Definition {
        guard let definition = definitions.first(where: { $0.id == id }) else {
            throw SyntaxError.unsupportedLanguage(id)
        }
        return definition
    }

    /// `id` の文法とクエリ。初回はクエリを読み込んでコンパイルする（数ミリ秒〜数十ミリ秒）。
    static func load(_ id: LanguageID) throws -> LoadedLanguage {
        if let loaded = loadedLanguages.withLock({ $0[id] }) {
            return loaded
        }
        let definition = try definition(for: id)
        let language = Language(language: definition.grammar.language)
        guard (Language.minimumCompatibleVersion...Language.version).contains(language.ABIVersion),
              let url = definition.grammar.queryURL(named: "highlights"),
              let query = try? language.query(contentsOf: url)
        else {
            throw SyntaxError.grammarUnavailable(id)
        }
        let captureKinds = (0..<query.captureCount).map { index -> TokenKind? in
            guard let name = query.captureName(for: index),
                  case .token(let kind) = CaptureNameMapping.resolve(name)
            else { return nil }
            return kind
        }
        let loaded = LoadedLanguage(
            id: id, language: language, highlightQuery: query,
            captureKinds: captureKinds, precedence: definition.precedence
        )
        // 同時に読み込んだときは、先に入れたほうを使う
        return loadedLanguages.withLock { cache in
            if let existing = cache[id] { return existing }
            cache[id] = loaded
            return loaded
        }
    }

    // MARK: - クエリの検査

    /// 取り込んだハイライトのクエリの検査結果
    public struct HighlightQueryReport: Sendable, Hashable {
        /// 対応表（`CaptureNameMapping`）にないキャプチャ名
        public var unknownCaptureNames: [String]
        /// 評価しない述語と指示（`#set!`、`#lua-match?` など）の名前
        public var unsupportedPredicates: [String]

        public var isClean: Bool { unknownCaptureNames.isEmpty && unsupportedPredicates.isEmpty }
    }

    /// `id` のハイライトのクエリに、対応表にないキャプチャ名や、評価しない述語が残っていないかを調べる。
    /// 評価する述語は `eq?`、`not-eq?`（文字列と比べるもの）、`match?`、`not-match?`、`any-of?`、`not-any-of?`
    /// だけで、これ以外の述語と指示が残っていると、意図と違う塗り方になる。
    /// クエリを取り込んだら（T18 など）、すべての言語で `isClean` であることをテストで確かめる。
    public static func validateHighlightQuery(for id: LanguageID) throws -> HighlightQueryReport {
        report(for: try load(id).highlightQuery)
    }

    /// `query` の検査結果（`validateHighlightQuery(for:)` の中身）
    static func report(for query: Query) -> HighlightQueryReport {
        let unknown = (0..<query.captureCount).compactMap { index -> String? in
            guard let name = query.captureName(for: index) else { return nil }
            return CaptureNameMapping.resolve(name) == .unknown ? name : nil
        }
        var unsupported: Set<String> = []
        for pattern in 0..<query.patternCount {
            for predicate in query.predicates(for: pattern) {
                switch predicate {
                case .eq(let strings, _) where strings.isEmpty:
                    // キャプチャどうしの比較。swift-tree-sitter は比べずに通す
                    unsupported.insert("eq?")
                case .notEq(let strings, _) where strings.isEmpty:
                    unsupported.insert("not-eq?")
                case .eq, .notEq, .match, .notMatch, .anyOf, .notAnyOf:
                    break
                case .isNot:
                    unsupported.insert("is-not?")
                case .set:
                    unsupported.insert("set!")
                case .generic(let name, _, _):
                    unsupported.insert(name)
                }
            }
        }
        return HighlightQueryReport(
            unknownCaptureNames: unknown.sorted(),
            unsupportedPredicates: unsupported.sorted()
        )
    }
}
