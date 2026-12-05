import SwiftTreeSitter

/// パースした結果（設計書 8.3）。パースした文書の写しと、tree-sitter の木を持つ。
///
/// 値は変わらず、複数のタスクから同時に使ってよい。tree-sitter の木は同時に複数のスレッドから
/// 使えないので、中の木は使うたびに `ts_tree_copy` で複製し（参照の数を増やすだけで速い）、
/// 複製は 1 回の処理の中だけで使う。中の木そのものは編集しない（`Tree.edit` も複製に対して行う）。
public struct SyntaxTree: Sendable {
    /// 言語
    public let language: LanguageID
    /// パースした文書
    public let text: String
    /// 文書の長さ（UTF-16 単位）
    public let utf16Length: Int
    /// 前の木から構文が変わった範囲（UTF-16 単位、この木の文書での位置）。位置の順で重ならない。
    ///
    /// `reparse` で作った木では、編集を当てた前の木とこの木の間で tree-sitter が構文の変わった範囲として
    /// 返すもの。構文が変わらない編集（識別子の中の入力など）では空になりうるので、編集した範囲そのものは
    /// 利用側が加える。`parse` で作った木では文書全体（空の文書では空）。
    public let changedRanges: [Range<Int>]

    /// tree-sitter の木。直接使わず、`workingCopy()` で複製して使う
    private let tree: Tree
    /// tree-sitter の位置（行と列）を求めるための LF の表
    let newlines: NewlineIndex

    init(
        language: LanguageID, text: String, utf16Length: Int, tree: Tree, newlines: NewlineIndex,
        changedRanges: [Range<Int>]
    ) {
        self.language = language
        self.text = text
        self.utf16Length = utf16Length
        self.changedRanges = changedRanges
        self.tree = tree
        self.newlines = newlines
    }

    /// この処理の中だけで使う木の複製
    func workingCopy() throws -> Tree {
        guard let copy = tree.copy() else { throw SyntaxError.grammarUnavailable(language) }
        return copy
    }

    /// 木を S 式で表したもの（テストで、増分パースと全体のパースの結果を比べるために使う）
    var sExpression: String? {
        (try? workingCopy())?.rootNode?.sExpressionString
    }

    /// 構文エラー（ERROR か MISSING の節）を含むか（テストで使う）
    var hasError: Bool {
        (try? workingCopy())?.rootNode?.hasError ?? false
    }
}
