import AppKit
import WorkspaceKit

/// TextKit のエンジンに依存する部分を隔てるプロトコル（設計書 8.1）。将来 TextKit 2 に移るときは実装を差し替える。
///
/// 行は 0 始まりで、`LineIndex` の行と同じ（CR、LF、CRLF のどれも区切り）。矩形はテキストビューの座標。
///
/// 設計書の `applyHighlights(_:in:theme:)` は、引数の型（`HighlightRun` は T16 の `SyntaxKit`、`SyntaxTheme` は
/// T17）ができる T17 で足す。textStorage に色を当てる下回りは `TextKit1EngineAdapter.applyForegroundColors(_:in:)`。
@MainActor
protocol TextEngineAdapter: AnyObject {
    /// 行の最初の行フラグメントの矩形（ガターの位置）。行が範囲外なら nil。
    /// 非連続レイアウトなので、レイアウトするのはその行の付近だけである
    func lineFragmentRect(forLine line: Int) -> CGRect?
    /// 表示中の文字の範囲（UTF-16）。表示範囲だけをレイアウトする
    func visibleCharacterRange() -> NSRange
    /// 行の先頭が見えるようにスクロールする。範囲外の行は最初か最後の行に収める
    func scrollToLine(_ line: Int)
}

/// `TextEngineAdapter` の TextKit 1 の実装。
///
/// 表示範囲の外のレイアウトを強制しない（計画 T10 の注意点）。文書全体を対象にする API
/// （`ensureLayout(for:)`、`usedRect(for:)` など）は呼ばない。
final class TextKit1EngineAdapter: TextEngineAdapter {
    private unowned let textView: NSTextView
    /// 行頭の表。文書が付いていなければ nil
    private let lineIndex: () -> LineIndex?

    init(textView: NSTextView, lineIndex: @escaping () -> LineIndex?) {
        self.textView = textView
        self.lineIndex = lineIndex
    }

    private var layoutManager: NSLayoutManager? { textView.layoutManager }
    private var textContainer: NSTextContainer? { textView.textContainer }

    // MARK: - TextEngineAdapter

    func lineFragmentRect(forLine line: Int) -> CGRect? {
        fragmentRect(forLine: line)
    }

    func visibleCharacterRange() -> NSRange {
        guard let layoutManager, let textContainer else { return NSRange(location: 0, length: 0) }
        var rect = textView.visibleRect
        rect.origin.x -= textView.textContainerOrigin.x
        rect.origin.y -= textView.textContainerOrigin.y
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    func scrollToLine(_ line: Int) {
        guard let lineIndex = lineIndex() else { return }
        let clamped = min(max(line, 0), lineIndex.lineCount - 1)
        textView.scrollRangeToVisible(NSRange(location: lineIndex.lineStart(clamped), length: 0))
    }

    // MARK: - エディタの描画に使う（TextKit 1 に固有）

    /// 行のすべての行フラグメント（折り返した行を含む）を合わせた矩形。幅はテキストビューの全幅。
    /// 行が表示範囲にかからなければ nil で、レイアウトを求めない（現在行の強調に使う）。
    ///
    /// `withoutAdditionalLayout` の問い合わせは、レイアウトが無効になった後の古い矩形を返すことがある
    /// （macOS 27.2 で確認）。そのため、表示範囲にかかる行に限ってレイアウトを許して求める。
    func lineRect(forLine line: Int) -> CGRect? {
        guard let lineIndex = lineIndex(), let layoutManager, (0..<lineIndex.lineCount).contains(line) else { return nil }
        let range = lineIndex.range(ofLine: line)
        let visible = visibleCharacterRange()
        guard range.lowerBound <= NSMaxRange(visible), range.upperBound >= visible.location,
              let first = fragmentRect(forLine: line) else { return nil }
        var rect = first
        if range.count > 1 {
            let lastGlyph = layoutManager.glyphIndexForCharacter(at: range.upperBound - 1)
            let last = layoutManager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
            if !last.isEmpty {
                rect = rect.union(last.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y))
            }
        }
        rect.origin.x = 0
        rect.size.width = textView.bounds.width
        return rect
    }

    /// textStorage の範囲の文字色を当てる（T17 の `applyHighlights` の下回り）。
    ///
    /// 属性だけの変化なので、文書の行頭の表（`bufferDidChange`）とアンドゥの履歴は変わらない。
    /// `range` の中で `runs` に含まれない部分は本文の色に戻す。
    func applyForegroundColors(_ runs: [(range: NSRange, color: NSColor)], in range: NSRange) {
        guard let textStorage = textView.textStorage else { return }
        textStorage.beginEditing()
        textStorage.addAttribute(.foregroundColor, value: NSColor.textColor, range: range)
        for run in runs {
            textStorage.addAttribute(.foregroundColor, value: run.color, range: NSIntersectionRange(run.range, range))
        }
        textStorage.endEditing()
    }

    // MARK: - 下回り

    /// 行の最初の行フラグメントの矩形。非連続レイアウトなので、レイアウトするのはその行の付近だけ
    private func fragmentRect(forLine line: Int) -> CGRect? {
        guard let lineIndex = lineIndex(), let layoutManager, let textContainer,
              (0..<lineIndex.lineCount).contains(line),
              lineIndex.utf16Length == layoutManager.textStorage?.length else { return nil }
        let start = lineIndex.lineStart(line)
        let length = lineIndex.utf16Length
        let rect: CGRect
        if start == length, line > 0 || length == 0 {
            // 改行で終わる文書の最後の空の行と、空の文書の行は、文字のない行フラグメント（extra line fragment）
            if length == 0 {
                layoutManager.ensureLayout(for: textContainer)   // 空の文書なので全体でも一瞬
            } else {
                layoutManager.ensureLayout(forCharacterRange: NSRange(location: length - 1, length: 1))
            }
            rect = layoutManager.extraLineFragmentRect
        } else {
            let glyph = layoutManager.glyphIndexForCharacter(at: start)
            rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        guard !rect.isEmpty else { return nil }
        return rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
    }
}
