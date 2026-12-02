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
}
