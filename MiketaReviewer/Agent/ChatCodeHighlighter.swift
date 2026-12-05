import AppKit
import SyntaxKit

/// 会話のコードブロックを `SyntaxKit` で塗る（設計書 2.3 の「エージェントの対話パネル」、8.3。AG-02）。
///
/// パースとハイライトのクエリはメインアクターの外で行い、結果の範囲（本文全体での UTF-16）だけを返す。
/// 色はエディタと同じテーマ（`SyntaxTheme`）の動的な色なので、外観を切り替えても塗り直さなくてよい。
nonisolated enum ChatCodeHighlighter {
    /// 塗る範囲と種別
    struct ColorRun: Hashable, Sendable {
        var range: NSRange
        var kind: TokenKind
    }

    /// 塗る対象のコードブロック
    struct Block: Sendable {
        var text: String
        var language: LanguageID
        /// 本文の中での開始位置（UTF-16）
        var location: Int
    }

    /// 言語の分かるコードブロックを取り出す
    static func blocks(in text: NSAttributedString, codeBlocks: [ChatMarkdown.CodeBlock]) -> [Block] {
        let string = text.string as NSString
        return codeBlocks.compactMap { block in
            guard let language = block.language, block.range.length > 0, NSMaxRange(block.range) <= string.length else { return nil }
            return Block(text: string.substring(with: block.range), language: language, location: block.range.location)
        }
    }

    /// 塗る範囲を求める。パースできないブロックは塗らない。キャンセルされたら空を返す
    @concurrent static func runs(for blocks: [Block], highlighter: any SyntaxHighlighting) async -> [ColorRun] {
        var result: [ColorRun] = []
        for block in blocks {
            guard !Task.isCancelled else { return [] }
            do {
                let tree = try await highlighter.parse(block.text, language: block.language)
                let highlights = try await highlighter.highlights(tree, in: 0..<tree.utf16Length)
                result += highlights.map { run in
                    ColorRun(range: NSRange(location: block.location + run.range.lowerBound, length: run.range.count), kind: run.kind)
                }
            } catch {
                continue
            }
        }
        return result
    }

    /// 色を当てる。本文の外にはみ出す範囲は捨てる
    @MainActor
    static func apply(_ runs: [ColorRun], to text: NSMutableAttributedString, theme: SyntaxTheme = .standard) {
        for run in runs where NSMaxRange(run.range) <= text.length {
            if let color = theme.color(for: run.kind) {
                text.addAttribute(.foregroundColor, value: color, range: run.range)
            }
        }
    }
}
