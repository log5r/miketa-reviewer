/// ハイライトの対象の言語（設計書 8.3）。
///
/// 値は `scripts/grammars.lock` の id と同じ文字列で、永続化に使ってよい。対応している言語の一覧と
/// ファイル名からの判定は `LanguageRegistry` が持つ。
public struct LanguageID: RawRepresentable, Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    public static let swift = LanguageID(rawValue: "swift")
    public static let json = LanguageID(rawValue: "json")
    public static let c = LanguageID(rawValue: "c")
    public static let cpp = LanguageID(rawValue: "cpp")
    public static let objectiveC = LanguageID(rawValue: "objc")
    public static let python = LanguageID(rawValue: "python")
    public static let javaScript = LanguageID(rawValue: "javascript")
    public static let typeScript = LanguageID(rawValue: "typescript")
    public static let tsx = LanguageID(rawValue: "tsx")
    public static let yaml = LanguageID(rawValue: "yaml")
    public static let toml = LanguageID(rawValue: "toml")
    public static let markdown = LanguageID(rawValue: "markdown")
    public static let bash = LanguageID(rawValue: "bash")
    public static let go = LanguageID(rawValue: "go")
    public static let rust = LanguageID(rawValue: "rust")
    public static let html = LanguageID(rawValue: "html")
    public static let css = LanguageID(rawValue: "css")
}
