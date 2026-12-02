/// キャプチャ名からトークン種別への対応表（設計書 8.3）。
///
/// 文法に同梱のクエリと、nvim-treesitter のクエリ（T18 で取り込む）のキャプチャ名の両方を、同じ表で引く。
/// 引き方は、キャプチャ名をそのまま表で探し、なければ末尾の `.` 区切りの要素を 1 つずつ外して探す
/// （`keyword.conditional.ternary` → `keyword.conditional` → `keyword`）。どこでも見つからない名前は
/// `.unknown` になり、取り込んだクエリの検査（`LanguageRegistry.validateHighlightQuery(for:)`）で見つかる。
/// `_` で始まる名前は述語のための内部のキャプチャなので、`.ignored` にする。
public enum CaptureNameMapping {
    /// 引いた結果
    public enum Resolution: Sendable, Hashable {
        /// その種別で塗る
        case token(TokenKind)
        /// 知っている名前だが塗らない（`spell` など）
        case ignored
        /// 表にない名前
        case unknown
    }

    /// `captureName`（先頭の `@` を除いた名前）を引く。
    public static func resolve(_ captureName: String) -> Resolution {
        if captureName.hasPrefix("_") { return .ignored }
        var name = Substring(captureName)
        while true {
            if let entry = table[String(name)] {
                return entry.map(Resolution.token) ?? .ignored
            }
            guard let dot = name.lastIndex(of: ".") else { return .unknown }
            name = name[..<dot]
        }
    }

    /// 対応表。値が nil の項目は、知っているが塗らない名前。
    static let table: [String: TokenKind?] = [
        // コメント
        "comment": .comment,
        "comment.documentation": .documentationComment,
        "string.documentation": .documentationComment,

        // キーワードとプリプロセッサ
        "keyword": .keyword,
        "conditional": .keyword,
        "repeat": .keyword,
        "exception": .keyword,
        "include": .keyword,
        "storageclass": .keyword,
        "type.qualifier": .keyword,
        "character.special": .keyword,  // ワイルドカードの `_` など
        "keyword.directive": .preprocessor,
        "preproc": .preprocessor,
        "define": .preprocessor,
        "function.macro": .preprocessor,
        "constant.macro": .preprocessor,

        // 文字列と文字
        "string": .string,
        "string.special": .string,
        "string.escape": .stringEscape,
        "escape": .stringEscape,
        "string.regexp": .regex,
        "string.regex": .regex,
        "string.special.url": .url,
        "string.special.key": .property,
        "string.special.symbol": .constant,
        "character": .character,

        // 数値と定数
        "number": .number,
        "float": .number,
        "boolean": .constant,
        "constant": .constant,

        // 型、関数、属性
        "type": .type,
        "function": .function,
        "method": .function,
        "constructor": .function,
        "attribute": .attribute,
        "annotation": .attribute,
        "decorator": .attribute,

        // 変数とメンバ
        "variable": .variable,
        "parameter": .variable,
        "variable.builtin": .builtinVariable,
        "variable.member": .property,
        "property": .property,
        "field": .property,
        "module": .namespace,
        "namespace": .namespace,
        "label": .label,

        // 演算子と句読点
        "operator": .operator,
        "punctuation": .punctuation,

        // マークアップ
        "tag": .tag,
        "tag.attribute": .tagAttribute,
        "tag.delimiter": .punctuation,
        "markup.heading": .markupHeading,
        "markup.strong": .markupStrong,
        "markup.italic": .markupEmphasis,
        "markup.link": .markupLink,
        "markup.link.url": .url,
        "markup.raw": .markupRaw,
        "markup.math": .markupRaw,
        "markup.list": .markupList,
        "markup.quote": .markupQuote,
        "markup.strikethrough": nil,
        "markup.underline": nil,
        "text.title": .markupHeading,
        "text.strong": .markupStrong,
        "text.emphasis": .markupEmphasis,
        "text.reference": .markupLink,
        "text.uri": .url,
        "text.literal": .markupRaw,

        // 塗らないもの（nvim の綴りの検査、表示の制御など）
        "spell": nil,
        "nospell": nil,
        "none": nil,
        "conceal": nil,
        "embedded": nil,
    ]
}
