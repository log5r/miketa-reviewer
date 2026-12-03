import AppKit
import SyntaxKit
import WorkspaceKit

/// TextKit のエンジンに依存する部分を隔てるプロトコル（設計書 8.1）。将来 TextKit 2 に移るときは実装を差し替える。
///
/// 行は 0 始まりで、`LineIndex` の行と同じ（CR、LF、CRLF のどれも区切り）。矩形はテキストビューの座標。
@MainActor
protocol TextEngineAdapter: AnyObject {
    /// 行の最初の行フラグメントの矩形（ガターの位置）。行が範囲外なら nil。
    /// 非連続レイアウトなので、レイアウトするのはその行の付近だけである
    func lineFragmentRect(forLine line: Int) -> CGRect?
    /// 表示中の文字の範囲（UTF-16）。表示範囲だけをレイアウトする
    func visibleCharacterRange() -> NSRange
    /// `range` の文字色をハイライトの結果にする（設計書 8.1）。`range` の中で `runs` に含まれない部分と、
    /// テーマが塗らない種別は本文の色に戻す。前景色だけを変える
    func applyHighlights(_ runs: [HighlightRun], in range: NSRange, theme: SyntaxTheme)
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

    func applyHighlights(_ runs: [HighlightRun], in range: NSRange, theme: SyntaxTheme) {
        var colored: [(range: NSRange, color: NSColor)] = []
        colored.reserveCapacity(runs.count)
        for run in runs {
            guard let color = theme.color(for: run.kind) else { continue }
            colored.append((NSRange(run.range), color))
        }
        applyForegroundColors(colored, in: range)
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

    /// textStorage の範囲の文字色を当てる（`applyHighlights` の下回り）。
    ///
    /// 属性だけの変化なので、文書の行頭の表（`bufferDidChange`）とアンドゥの履歴は変わらない。
    /// `range` の中で `runs` に含まれない部分は本文の色に戻す。後の区間が前の区間に重なれば、後の色が勝つ。
    ///
    /// 今の色と違う部分だけを書き換える（色が同じなら textStorage に触れない）。NSTextStorage は属性の区間を
    /// 配列で持ち、区間を分けたりまとめたりするたびに後ろの区間を詰め直すので、塗り終えた大きな文書の途中を
    /// 塗り直すと、同じ色を当て直すだけでも後ろの区間の数に比例して遅くなる（10 万行で 1 行に数十ミリ秒。実機）。
    func applyForegroundColors(_ runs: [(range: NSRange, color: NSColor)], in range: NSRange) {
        guard let textStorage = textView.textStorage else { return }
        let range = NSIntersectionRange(range, NSRange(location: 0, length: textStorage.length))
        guard range.length > 0 else { return }

        // 塗りたい色（`palette` の番号）。0 は本文の色
        var palette: [NSColor] = [NSColor.textColor]
        var paletteIndex: [ObjectIdentifier: Int32] = [ObjectIdentifier(palette[0]): 0]
        func index(of color: NSColor) -> Int32 {
            if let index = paletteIndex[ObjectIdentifier(color)] { return index }
            let index = Int32(palette.count)
            palette.append(color)
            paletteIndex[ObjectIdentifier(color)] = index
            return index
        }
        var wanted = [Int32](repeating: 0, count: range.length)
        for run in runs {
            let clipped = NSIntersectionRange(run.range, range)
            guard clipped.length > 0 else { continue }
            let value = index(of: run.color)
            for offset in (clipped.location - range.location)..<(NSMaxRange(clipped) - range.location) {
                wanted[offset] = value
            }
        }

        // 今の色。パレットにない色（と色がないところ）は `Int32.max` で、必ず書き換える
        var current = [Int32](repeating: Int32.max, count: range.length)
        textStorage.enumerateAttribute(.foregroundColor, in: range) { value, subrange, _ in
            guard let color = value as? NSColor, let index = paletteIndex[ObjectIdentifier(color)] else { return }
            for offset in (subrange.location - range.location)..<(NSMaxRange(subrange) - range.location) {
                current[offset] = index
            }
        }

        // 違う部分を、塗りたい色ごとの区間にまとめて書き換える
        var changes: [(range: NSRange, color: NSColor)] = []
        var offset = 0
        while offset < range.length {
            guard wanted[offset] != current[offset] else {
                offset += 1
                continue
            }
            let value = wanted[offset]
            var end = offset + 1
            while end < range.length, wanted[end] == value, wanted[end] != current[end] { end += 1 }
            changes.append((NSRange(location: range.location + offset, length: end - offset), palette[Int(value)]))
            offset = end
        }
        guard !changes.isEmpty else { return }
        textStorage.beginEditing()
        for change in changes {
            textStorage.addAttribute(.foregroundColor, value: change.color, range: change.range)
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
