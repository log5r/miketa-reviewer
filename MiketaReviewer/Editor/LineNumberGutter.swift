import AppKit
import WorkspaceKit

/// 行番号を描くガター（設計書 8.1。仕様 ED-02）。`NSRulerView` のサブクラスで、スクロールビューの縦のルーラーに置く。
///
/// 描くのは表示中の行だけで、行の位置はその行の行フラグメントから求める（表示範囲の外のレイアウトを
/// 強制しない）。行番号は文書の `LineIndex` から引き、ガターの側で行頭を数え直さない。
///
/// アクセシビリティ: 行番号は本文の NSTextView が読み上げに出す情報（挿入位置の行番号）と重なる飾りなので、
/// VoiceOver の要素にしない（HIG。読み上げの対象を本文に絞る）。
final class LineNumberGutter: NSRulerView {
    static let accessibilityIdentifierValue = "editor-line-numbers"

    private weak var codeTextView: CodeTextView?
    /// 行番号の桁数の最小値。桁数が増えたときだけ幅を変える
    private static let minimumDigits = 3
    private static let leadingPadding: CGFloat = 8
    private static let trailingPadding: CGFloat = 6
    private var digitCount = 0
    /// 行番号の数字のグリフ。スクロールと入力のたびに描くので、文字列の組版を避けてグリフを直接描く
    private var digitGlyphs: DigitGlyphs

    /// スクロールビューには、`NSScrollView.verticalRulerView` に設定したときに結び付く
    init(textView: CodeTextView) {
        codeTextView = textView
        digitGlyphs = DigitGlyphs(font: Self.numberFont(for: textView.textStyle.font))
        super.init(scrollView: nil, orientation: .verticalRuler)
        clientView = textView
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
        // 既定（macOS 14 以降は false）のままだと、描画の範囲が境界を越え、背景の塗りが本文とタブバーを覆う（実機、設計書 8.1）
        clipsToBounds = true
        setAccessibilityElement(false)
        setAccessibilityLabel(String(localized: "Line Numbers", comment: "Accessibility label of the editor's line number gutter"))
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        updateThickness()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override var isOpaque: Bool { true }

    // MARK: - 幅

    /// 行数の桁数に合わせて幅を変える。桁数が変わったときだけ変える
    func updateThickness() {
        let lineCount = codeTextView?.document?.lineIndex.lineCount ?? 1
        let digits = max(String(lineCount).count, Self.minimumDigits)
        guard digits != digitCount else { return }
        digitCount = digits
        ruleThickness = ceil(Self.leadingPadding + digitGlyphs.advance * CGFloat(digits) + Self.trailingPadding)
    }

    /// 本文のフォントが変わったときに呼ぶ
    func fontDidChange() {
        digitGlyphs = DigitGlyphs(font: Self.numberFont(for: codeTextView?.textStyle.font))
        digitCount = 0
        updateThickness()
        needsDisplay = true
    }

    /// 行番号のフォント。本文より 1 ポイント小さい、数字が等幅のシステムフォント
    private static func numberFont(for editorFont: NSFont?) -> NSFont {
        let size = max((editorFont?.pointSize ?? NSFont.systemFontSize) - 1, 9)
        return NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    // MARK: - 描画

    override func drawHashMarksAndLabels(in rect: NSRect) {
        (codeTextView?.backgroundColor ?? .textBackgroundColor).setFill()
        rect.intersection(bounds).fill()
        guard let textView = codeTextView, let lineIndex = textView.document?.lineIndex,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let engine = textView.engine
        let lines = GutterLines.lines(in: engine.visibleCharacterRange(), lineIndex: lineIndex)
        let currentLine = textView.insertionPointLine
        let ascender = ceil(textView.textStyle.font.ascender)
        let right = bounds.width - Self.trailingPadding
        var drawsCurrentColor: Bool?
        for line in lines {
            guard let fragment = engine.lineFragmentRect(forLine: line) else { continue }
            let top = convert(NSPoint(x: 0, y: fragment.minY), from: textView).y
            guard top < rect.maxY, top + fragment.height > rect.minY else { continue }
            let isCurrent = line == currentLine
            if drawsCurrentColor != isCurrent {
                (isCurrent ? NSColor.labelColor : NSColor.secondaryLabelColor).setFill()
                drawsCurrentColor = isCurrent
            }
            // 本文の 1 行目のベースラインにそろえる
            digitGlyphs.draw(line + 1, rightEdge: right, baseline: top + ascender, in: context)
        }
    }
}

/// 行番号の数字（0〜9）のグリフと送り幅。数字が等幅のフォントで作る
private struct DigitGlyphs {
    let font: NSFont
    let glyphs: [CGGlyph]
    /// 数字 1 つの送り幅
    let advance: CGFloat

    init(font: NSFont) {
        self.font = font
        let characters = Array("0123456789".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count)
        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        self.glyphs = glyphs
        advance = advances.map(\.width).max() ?? 0
    }

    /// `number` を右端 `rightEdge`、ベースライン `baseline` にそろえて描く。色は呼び出し側で塗りの色に設定する
    func draw(_ number: Int, rightEdge: CGFloat, baseline: CGFloat, in context: CGContext) {
        var digits: [CGGlyph] = []
        var rest = number
        repeat {
            digits.append(glyphs[rest % 10])
            rest /= 10
        } while rest > 0
        digits.reverse()
        let positions = digits.indices.map { index in
            CGPoint(x: rightEdge - CGFloat(digits.count - index) * advance, y: 0)
        }
        // ガターは上下を反転した座標系なので、ベースラインを原点にして y 軸を戻してから描く
        context.saveGState()
        context.translateBy(x: 0, y: baseline)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        CTFontDrawGlyphs(font, digits, positions, digits.count, context)
        context.restoreGState()
    }
}

/// ガターが描く行の範囲（純粋な関数）。
nonisolated enum GutterLines {
    /// 表示中の文字の範囲 `visible` にかかる行。範囲の終わりが行頭に当たるときはその行も含める
    /// （改行で終わる文書の最後の空の行を描くため）。CR、LF、CRLF のどれも区切りとして扱う（`LineIndex`）。
    static func lines(in visible: NSRange, lineIndex: LineIndex) -> ClosedRange<Int> {
        let length = lineIndex.utf16Length
        let lower = min(max(visible.location, 0), length)
        let upper = min(max(NSMaxRange(visible), lower), length)
        return lineIndex.line(containing: lower)...lineIndex.line(containing: upper)
    }
}
