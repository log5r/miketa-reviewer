import AppKit
import DiffCore
import WorkspaceKit

/// 行番号を描くガター（設計書 8.1。仕様 ED-02）。`NSRulerView` のサブクラスで、スクロールビューの縦のルーラーに置く。
///
/// 描くのは表示中の行だけで、行の位置はその行の行フラグメントから求める（表示範囲の外のレイアウトを
/// 強制しない）。行番号は文書の `LineIndex` から引き、ガターの側で行頭を数え直さない。
///
/// 右端の列に、HEAD との差の印（T50。仕様 ED-07）を描く。追加は塗った帯、変更は枠の帯、削除は境界を指す三角で、
/// 色だけでなく形でも区別する。印をクリックすると `onMarkerClick` に知らせる（ポップオーバーはエディタの画面が出す）。
///
/// 左端の列に、レビューコメントの印（T72。仕様 RV-02）を、コメントの範囲の最後の行に描く。クリックすると `onCommentClick` に知らせる。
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
    /// 変更マーカーの列の幅（行番号の右）
    static let markerColumnWidth: CGFloat = 7
    /// 変更マーカーの帯の幅
    private static let markerBarWidth: CGFloat = 4
    /// レビューコメントの印の列の幅（左端。T72）
    static let commentColumnWidth: CGFloat = 12
    /// レビューコメントの印の大きさ
    private static let commentMarkSize: CGFloat = 10
    private var digitCount = 0
    /// 行番号の数字のグリフ。スクロールと入力のたびに描くので、文字列の組版を避けてグリフを直接描く
    private var digitGlyphs: DigitGlyphs
    /// 変更マーカー（T50）。新側の行の順。変わったら描き直す
    var changeMarkers: [ChangeMarker] = [] {
        didSet {
            if changeMarkers != oldValue { needsDisplay = true }
        }
    }
    /// 印をクリックした。印と、ガターの座標での印の矩形
    var onMarkerClick: (@MainActor (ChangeMarker, NSRect) -> Void)?
    /// レビューコメントの印を描く行（0 始まり。T72）。変わったら描き直す
    var commentLines: Set<Int> = [] {
        didSet {
            if commentLines != oldValue { needsDisplay = true }
        }
    }
    /// レビューコメントの印をクリックした。行（0 始まり）と、ガターの座標での印の矩形
    var onCommentClick: (@MainActor (Int, NSRect) -> Void)?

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
        ruleThickness = ceil(Self.commentColumnWidth + Self.leadingPadding + digitGlyphs.advance * CGFloat(digits) + Self.trailingPadding + Self.markerColumnWidth)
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
        let right = bounds.width - Self.markerColumnWidth - Self.trailingPadding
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
        drawChangeMarkers(lines: lines, in: rect)
        drawCommentMarks(lines: lines, in: rect)
    }

    // MARK: - レビューコメントの印（T72）

    private static let commentImage: NSImage? = NSImage(systemSymbolName: "text.bubble.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
        )

    private func drawCommentMarks(lines: ClosedRange<Int>, in rect: NSRect) {
        guard !commentLines.isEmpty, let image = Self.commentImage else { return }
        for line in commentLines where lines.contains(line) {
            guard let markRect = commentRect(forLine: line), markRect.intersects(rect) else { continue }
            image.draw(in: markRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    /// 行のコメントの印の矩形（ガターの座標）。表示範囲の外の行や、行の数を超えた行は nil
    func commentRect(forLine line: Int) -> NSRect? {
        guard let textView = codeTextView, let lineIndex = textView.document?.lineIndex, line < lineIndex.lineCount,
              let fragment = textView.engine.lineRect(forLine: line)
        else { return nil }
        let top = convert(NSPoint(x: 0, y: fragment.minY), from: textView).y
        let size = Self.commentMarkSize
        let height = min(fragment.height, size)
        return NSRect(x: (Self.commentColumnWidth - size) / 2, y: top + (fragment.height - height) / 2, width: size, height: height)
    }

    /// 点（ガターの座標）にあるコメントの印の行
    func commentLine(at point: NSPoint) -> (line: Int, rect: NSRect)? {
        guard point.x < Self.commentColumnWidth + 2, !commentLines.isEmpty, let textView = codeTextView,
              let lineIndex = textView.document?.lineIndex
        else { return nil }
        let lines = GutterLines.lines(in: textView.engine.visibleCharacterRange(), lineIndex: lineIndex)
        for line in commentLines.sorted() where lines.contains(line) {
            guard let rect = commentRect(forLine: line), point.y >= rect.minY - 3, point.y <= rect.maxY + 3 else { continue }
            return (line, rect)
        }
        return nil
    }

    // MARK: - 変更マーカー（T50）

    /// 表示中の行に掛かる印を描く
    private func drawChangeMarkers(lines: ClosedRange<Int>, in rect: NSRect) {
        for marker in ChangeMarkers.markers(in: lines, of: changeMarkers) {
            guard let markerRect = markerRect(for: marker, visibleLines: lines), markerRect.intersects(rect) else { continue }
            ChangeMarkerStyle.draw(marker.kind, in: markerRect)
        }
    }

    /// 印の矩形（ガターの座標）。表示範囲の外の行は求めない（レイアウトを強制しない）。描けなければ nil
    func markerRect(for marker: ChangeMarker, visibleLines: ClosedRange<Int>) -> NSRect? {
        guard let textView = codeTextView, let lineCount = textView.document?.lineIndex.lineCount else { return nil }
        let engine = textView.engine
        let x = bounds.width - Self.markerColumnWidth + 1
        switch marker.kind {
        case .added, .modified:
            let first = max(marker.lines.lowerBound, visibleLines.lowerBound)
            let last = min(marker.lines.upperBound - 1, visibleLines.upperBound, lineCount - 1)
            guard first <= last, let top = engine.lineRect(forLine: first), let bottom = engine.lineRect(forLine: last) else { return nil }
            let minY = convert(NSPoint(x: 0, y: top.minY), from: textView).y
            let maxY = convert(NSPoint(x: 0, y: bottom.maxY), from: textView).y
            return NSRect(x: x, y: minY, width: Self.markerBarWidth, height: max(maxY - minY, 1))
        case .deleted:
            // 境界の行の上端。境界がファイルの末尾（最後の行の後）なら、最後の行の下端
            let boundary = marker.lines.lowerBound
            let y: CGFloat
            if boundary < lineCount, let below = engine.lineRect(forLine: boundary) {
                y = convert(NSPoint(x: 0, y: below.minY), from: textView).y
            } else if boundary > 0, boundary - 1 < lineCount, let above = engine.lineRect(forLine: boundary - 1) {
                y = convert(NSPoint(x: 0, y: above.maxY), from: textView).y
            } else {
                return nil
            }
            let half = ChangeMarkerStyle.deletionHalfHeight
            return NSRect(x: x, y: y - half, width: Self.markerColumnWidth - 1, height: half * 2)
        }
    }

    /// 点（ガターの座標）にある印。印の列と、その左の少しの幅をクリックの範囲にする
    func marker(at point: NSPoint) -> (marker: ChangeMarker, rect: NSRect)? {
        guard point.x >= bounds.width - Self.markerColumnWidth - 4, let textView = codeTextView,
              let lineIndex = textView.document?.lineIndex
        else { return nil }
        let lines = GutterLines.lines(in: textView.engine.visibleCharacterRange(), lineIndex: lineIndex)
        var hit: (marker: ChangeMarker, rect: NSRect)?
        for marker in ChangeMarkers.markers(in: lines, of: changeMarkers) {
            guard let rect = markerRect(for: marker, visibleLines: lines), point.y >= rect.minY - 2, point.y <= rect.maxY + 2 else { continue }
            // 削除の境界は帯と重なりうるので、より近い（小さい）ほうを選ぶ
            if hit == nil || rect.height < hit!.rect.height {
                hit = (marker, rect)
            }
        }
        return hit
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let comment = commentLine(at: point), let onCommentClick {
            onCommentClick(comment.line, comment.rect)
            return
        }
        guard let hit = marker(at: point), let onMarkerClick else {
            super.mouseDown(with: event)
            return
        }
        onMarkerClick(hit.marker, hit.rect)
    }
}

/// 変更マーカーの形と色（T50。仕様 ED-07、NFR-09）。色はシステムの色で、外観と「コントラストを上げる」に従う
enum ChangeMarkerStyle {
    /// 削除の三角の高さの半分
    static let deletionHalfHeight: CGFloat = 4

    static func color(for kind: ChangeMarker.Kind) -> NSColor {
        switch kind {
        case .added: .systemGreen
        case .modified: .systemBlue
        case .deleted: .systemRed
        }
    }

    /// `rect` に印を描く。追加は塗った帯、変更は枠の帯（中を淡く塗る）、削除は右を指す三角
    static func draw(_ kind: ChangeMarker.Kind, in rect: NSRect) {
        let color = color(for: kind)
        switch kind {
        case .added:
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        case .modified:
            let inset = rect.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: inset, xRadius: 1, yRadius: 1)
            color.withAlphaComponent(0.25).setFill()
            path.fill()
            color.setStroke()
            path.lineWidth = 1
            path.stroke()
        case .deleted:
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.minX, y: rect.minY))
            path.line(to: NSPoint(x: rect.maxX, y: rect.midY))
            path.line(to: NSPoint(x: rect.minX, y: rect.maxY))
            path.close()
            color.setFill()
            path.fill()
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
