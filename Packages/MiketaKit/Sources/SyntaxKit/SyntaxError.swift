/// `SyntaxKit` のエラー（設計書 9 章）。公開 API が投げるのは、これと `CancellationError` だけ。
public enum SyntaxError: Error, Sendable, Hashable {
    /// 対応していない言語
    case unsupportedLanguage(LanguageID)
    /// 文法かクエリを読み込めない（取り込みの誤り。ABI が合わない、クエリが文法と合わないなど）
    case grammarUnavailable(LanguageID)
    /// `TextEdit` が木の文書と新しい文書に合わない
    case editOutOfBounds
}
