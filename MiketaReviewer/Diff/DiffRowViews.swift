import AppKit
import DiffCore
import SyntaxKit

/// 差分ビューの表（T42。設計書 8.2）。横向きのスクロールを本文のずれに変える（本文は折り返さず、行番号はずらさない）
final class DiffTableView: NSTableView {
    /// 横向きのスクロールを受ける。引数は本文を右へ動かす量（ポイント。負なら左へ）
    var horizontalScrollHandler: ((CGFloat) -> Void)?

    override func scrollWheel(with event: NSEvent) {
        // トラックパッドの横の動きと Shift+ホイール（AppKit が横の量にする）は本文のずれに変え、縦は表に任せる
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY), let horizontalScrollHandler {
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            horizontalScrollHandler(event.scrollingDeltaX * scale)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// 行の描き方で共有する値。差分ビューのコントローラが 1 つ持ち、行のセルが描くときに読む
@MainActor
final class DiffRenderContext {
    var layout: DiffLayout
    var style: EditorTextStyle
    var displayOptions: DiffPresentation.DisplayOptions
    /// シンタックスハイライトの色（エディタと同じ。T44）
    let theme: SyntaxTheme
    /// 本文のずれ（ポイント。0 以上）。左右（インラインでは 1 つ）の本文に同じ量を当てる
    var horizontalOffset: CGFloat = 0
    /// 行番号の欄の幅
    var numberWidth: CGFloat = 0
    /// 記号の欄の幅
    var markerWidth: CGFloat = 0
    private(set) var textAttributes: [NSAttributedString.Key: Any] = [:]
    private(set) var numberAttributes: [NSAttributedString.Key: Any] = [:]

    init(
        layout: DiffLayout, style: EditorTextStyle, displayOptions: DiffPresentation.DisplayOptions, lineCount: Int,
        theme: SyntaxTheme = .standard
    ) {
        self.layout = layout
        self.style = style
        self.displayOptions = displayOptions
        self.theme = theme
        update(lineCount: lineCount)
    }

    /// 字体と行の数から、属性と欄の幅を決め直す
    func update(lineCount: Int) {
        textAttributes = [.font: style.font, .paragraphStyle: style.paragraphStyle, .foregroundColor: NSColor.textColor]
        numberAttributes = [.font: style.font, .foregroundColor: NSColor.secondaryLabelColor]
        let digits = max(String(max(lineCount, 1)).count, 2)
        numberWidth = ceil(style.spaceWidth * CGFloat(digits)) + 12
        markerWidth = ceil(style.spaceWidth) + 8
    }

    /// 行の高さ（固定。フォントの行の高さ + 4 ポイント。展開のボタンが収まるよう 20 ポイント以上）
    var rowHeight: CGFloat {
        max(ceil(NSLayoutManager().defaultLineHeight(for: style.font)) + 4, 20)
    }

    /// 本文の欄の幅
    func textWidth(inRowWidth width: CGFloat) -> CGFloat {
        switch layout {
        case .sideBySide: max(width / 2 - numberWidth - markerWidth, 0)
        case .inline: max(width - numberWidth * 2 - markerWidth, 0)
        }
    }

    /// 本文の属性つき文字列。ハイライトの前景色と、行内差分の強調の背景を重ねる（T44。DF-02、DF-03）。
    /// 「カラーで区別しない」のときは、強調した範囲に下線も引く
    func attributedText(for side: DiffLineSide) -> NSAttributedString {
        let string = NSMutableAttributedString(string: side.text, attributes: textAttributes)
        let length = string.length
        func clamped(_ range: Range<Int>) -> NSRange? {
            let lower = min(max(range.lowerBound, 0), length)
            let upper = min(max(range.upperBound, lower), length)
            return lower < upper ? NSRange(location: lower, length: upper - lower) : nil
        }
        for run in side.highlights {
            if let color = theme.color(for: run.kind), let range = clamped(run.range) {
                string.addAttribute(.foregroundColor, value: color, range: range)
            }
        }
        if let changes = side.changes,
            let background = DiffPresentation.inlineChangeBackground(for: side.kind, increasedContrast: displayOptions.increasedContrast) {
            for change in changes {
                guard let range = clamped(change) else { continue }
                string.addAttribute(.backgroundColor, value: background, range: range)
                if displayOptions.differentiateWithoutColor {
                    string.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                }
            }
        }
        return string
    }

    func markerAttributes(for kind: DiffPresentation.LineKind) -> [NSAttributedString.Key: Any] {
        let weight: NSFont.Weight = displayOptions.differentiateWithoutColor ? .heavy : .regular
        let font = NSFont.monospacedSystemFont(ofSize: style.font.pointSize, weight: weight)
        return [.font: font, .foregroundColor: DiffPresentation.markerColor(for: kind)]
    }
}

/// 差分の 1 行の片側（並列）か全体（インライン）
struct DiffLineSide: Equatable {
    var kind: DiffPresentation.LineKind
    var oldNumber: Int?
    var newNumber: Int?
    var text: String
    /// シンタックスハイライト（行の中の UTF-16 の範囲。T44）
    var highlights: [HighlightRun] = []
    /// 行内差分の強調する範囲。nil は強調しない（T44）
    var changes: [Range<Int>]? = nil
}

/// 文脈・追加・削除・詰め行のセル。行番号、記号、本文を自分で描く（行ごとにビューを積まず、描画を軽くする）
final class DiffLineCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DiffLineCell")
    weak var context: DiffRenderContext?
    /// 並列は左右、インラインは `left` だけ
    private(set) var left: DiffLineSide?
    private(set) var right: DiffLineSide?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    func configure(left: DiffLineSide?, right: DiffLineSide?, accessibilityLabel: String, context: DiffRenderContext) {
        self.left = left
        self.right = right
        self.context = context
        setAccessibilityLabel(accessibilityLabel)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context else { return }
        switch context.layout {
        case .sideBySide:
            let half = bounds.width / 2
            drawSide(left, in: NSRect(x: 0, y: 0, width: half, height: bounds.height), showsNewNumber: false, context: context)
            drawSide(right, in: NSRect(x: half, y: 0, width: bounds.width - half, height: bounds.height), showsNewNumber: true, context: context)
            NSColor.separatorColor.setFill()
            NSRect(x: half - 0.5, y: 0, width: 1, height: bounds.height).fill()
        case .inline:
            drawInline(left, context: context)
        }
    }

    private func drawSide(_ side: DiffLineSide?, in rect: NSRect, showsNewNumber: Bool, context: DiffRenderContext) {
        guard let side else { return }
        if side.kind == .filler {
            drawFiller(in: rect)
            return
        }
        if let background = DiffPresentation.background(for: side.kind, increasedContrast: context.displayOptions.increasedContrast) {
            background.setFill()
            rect.fill()
        }
        let number = DiffPresentation.lineNumber(showsNewNumber ? side.newNumber : side.oldNumber)
        drawNumber(number, in: NSRect(x: rect.minX, y: rect.minY, width: context.numberWidth, height: rect.height), context: context)
        let markerRect = NSRect(x: rect.minX + context.numberWidth, y: rect.minY, width: context.markerWidth, height: rect.height)
        drawMarker(side.kind, in: markerRect, context: context)
        let textRect = NSRect(x: markerRect.maxX, y: rect.minY, width: max(rect.maxX - markerRect.maxX, 0), height: rect.height)
        drawText(side, in: textRect, context: context)
    }

    private func drawInline(_ side: DiffLineSide?, context: DiffRenderContext) {
        guard let side else { return }
        if let background = DiffPresentation.background(for: side.kind, increasedContrast: context.displayOptions.increasedContrast) {
            background.setFill()
            bounds.fill()
        }
        let width = context.numberWidth
        drawNumber(DiffPresentation.lineNumber(side.oldNumber), in: NSRect(x: 0, y: 0, width: width, height: bounds.height), context: context)
        drawNumber(DiffPresentation.lineNumber(side.newNumber), in: NSRect(x: width, y: 0, width: width, height: bounds.height), context: context)
        let markerRect = NSRect(x: width * 2, y: 0, width: context.markerWidth, height: bounds.height)
        drawMarker(side.kind, in: markerRect, context: context)
        drawText(side, in: NSRect(x: markerRect.maxX, y: 0, width: max(bounds.width - markerRect.maxX, 0), height: bounds.height), context: context)
    }

    private func drawNumber(_ number: String, in rect: NSRect, context: DiffRenderContext) {
        guard !number.isEmpty else { return }
        let string = NSAttributedString(string: number, attributes: context.numberAttributes)
        let size = string.size()
        string.draw(at: NSPoint(x: rect.maxX - 6 - size.width, y: rect.minY + (rect.height - size.height) / 2))
    }

    private func drawMarker(_ kind: DiffPresentation.LineKind, in rect: NSRect, context: DiffRenderContext) {
        let marker = DiffPresentation.marker(for: kind)
        guard !marker.isEmpty else { return }
        let string = NSAttributedString(string: marker, attributes: context.markerAttributes(for: kind))
        let size = string.size()
        string.draw(at: NSPoint(x: rect.minX + (rect.width - size.width) / 2, y: rect.minY + (rect.height - size.height) / 2))
    }

    private func drawText(_ side: DiffLineSide, in rect: NSRect, context: DiffRenderContext) {
        guard !side.text.isEmpty, rect.width > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        let string = context.attributedText(for: side)
        let height = string.size().height
        string.draw(at: NSPoint(x: rect.minX + 2 - context.horizontalOffset, y: rect.minY + (rect.height - height) / 2))
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 詰め行は斜線の模様（色だけに頼らず、行がないことを示す）
    private func drawFiller(in rect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: rect).addClip()
        let path = NSBezierPath()
        let spacing: CGFloat = 8
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: NSPoint(x: x, y: rect.maxY))
            path.line(to: NSPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        path.lineWidth = 1
        DiffPresentation.fillerStroke.setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// ファイル見出しとハンク見出しのセル
final class DiffHeaderCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DiffHeaderCell")
    let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityElement(false)
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(text: String, font: NSFont, color: NSColor, accessibilityLabel: String) {
        label.stringValue = text
        label.font = font
        label.textColor = color
        setAccessibilityLabel(accessibilityLabel)
    }

    override func draw(_ dirtyRect: NSRect) {
        DiffPresentation.headerBackground.setFill()
        bounds.fill()
    }
}

/// 折りたたみの行のセル（隠れた行の数と、展開のボタン）
final class DiffCollapsedCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DiffCollapsedCell")
    let label = NSTextField(labelWithString: "")
    private(set) var buttons: [DiffExpansionDirection: NSButton] = [:]
    /// ボタンを押した
    var expandHandler: ((DiffExpansionDirection) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        for direction in DiffExpansionDirection.allCases {
            let title = DiffPresentation.expandTitle(direction)
            let image = NSImage(systemSymbolName: DiffPresentation.expandSymbol(direction), accessibilityDescription: title)
                ?? NSImage()
            let button = NSButton(image: image, target: self, action: #selector(buttonPressed(_:)))
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.isBordered = false
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.tag = DiffExpansionDirection.allCases.firstIndex(of: direction) ?? 0
            buttons[direction] = button
            stack.addArrangedSubview(button)
        }
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = .secondaryLabelColor
        label.setAccessibilityElement(false)
        stack.addArrangedSubview(label)
        addSubview(stack)
        textField = label
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(count: Int, showsUp: Bool, showsDown: Bool) {
        label.stringValue = DiffPresentation.collapsedLabel(count: count)
        setAccessibilityLabel(label.stringValue)
        // 先頭の領域には上のハンクがないので「下へ」を、末尾の領域には下のハンクがないので「上へ」を出さない
        buttons[.up]?.isHidden = !showsUp
        buttons[.down]?.isHidden = !showsDown
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        let direction = DiffExpansionDirection.allCases[sender.tag]
        expandHandler?(direction)
    }

    override func draw(_ dirtyRect: NSRect) {
        DiffPresentation.headerBackground.setFill()
        bounds.fill()
    }
}
