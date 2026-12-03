/// ハイライトのトークン種別（設計書 8.3）。
///
/// キャプチャ名は文法やクエリの出どころ（文法に同梱、nvim-treesitter）で揺れるので、`CaptureNameMapping` で
/// この種別にまとめる。色はアプリの `SyntaxTheme` が種別ごとに決める。値は Xcode の配色の区分に近い粒度にし、
/// テーマが同じ色を割り当てて区別しないのは構わない。
public enum TokenKind: String, Sendable, Hashable, CaseIterable, Codable {
    /// コメント（`comment`）
    case comment
    /// ドキュメントコメント（`comment.documentation`、Python の docstring など）
    case documentationComment
    /// キーワード（`keyword`、`conditional`、`repeat` など）
    case keyword
    /// プリプロセッサの命令とマクロ（`keyword.directive`、`function.macro`、`constant.macro`）
    case preprocessor
    /// 文字列（`string`）
    case string
    /// 文字のリテラル（`character`）
    case character
    /// 文字列の中のエスケープ（`string.escape`、`escape`）
    case stringEscape
    /// 正規表現のリテラル（`string.regexp`）
    case regex
    /// URL（`string.special.url`、`markup.link.url`）
    case url
    /// 数値（`number`、`number.float`）
    case number
    /// 定数と真偽値、nil（`constant`、`boolean`）
    case constant
    /// 型（`type`、`type.builtin`）
    case type
    /// 関数とメソッド（`function`、`function.call`、`function.method`、`constructor`）
    case function
    /// 属性（`attribute`、`decorator`）
    case attribute
    /// 変数と引数（`variable`、`variable.parameter`）
    case variable
    /// 組み込みの変数（`variable.builtin`。`self`、`this` など）
    case builtinVariable
    /// プロパティとメンバ、JSON のキー（`property`、`variable.member`、`string.special.key`）
    case property
    /// モジュールと名前空間（`module`、`namespace`）
    case namespace
    /// ラベル（`label`）
    case label
    /// 演算子（`operator`）
    case `operator`
    /// 句読点と括弧（`punctuation`）
    case punctuation
    /// マークアップのタグ（`tag`）
    case tag
    /// マークアップのタグの属性（`tag.attribute`）
    case tagAttribute
    /// 見出し（`markup.heading`）
    case markupHeading
    /// 強調（太字。`markup.strong`）
    case markupStrong
    /// 強調（斜体。`markup.italic`）
    case markupEmphasis
    /// リンクの文字列（`markup.link`）
    case markupLink
    /// コードのスパンとブロック（`markup.raw`）
    case markupRaw
    /// リストの記号（`markup.list`）
    case markupList
    /// 引用（`markup.quote`）
    case markupQuote
}
