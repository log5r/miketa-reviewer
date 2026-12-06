import AppKit
import DiffCore
import SyntaxKit
import WorkspaceKit

/// 差分ビューの表（T42。設計書 8.2）。横向きのスクロールを本文のずれに変える（折り返さないとき。行番号はずらさない）。
/// 本文の欄のクリックは文字の選択に回す（T45）
final class DiffTableView: NSTableView {
    /// 横向きのスクロールを受ける。引数は本文を右へ動かす量（ポイント。負なら左へ）
    var horizontalScrollHandler: ((CGFloat) -> Void)?
    /// マウスのボタンを押した。文字の選択として扱ったら true を返す（行の選択にしない）
    var mouseDownHandler: ((NSEvent) -> Bool)?
    /// 最初の応答者になった・やめた（文字の選択の色を変える）
    var firstResponderHandler: ((Bool) -> Void)?
    /// 幅が変わった（コメントの行の高さを測り直す。T71）
    var widthChangeHandler: (() -> Void)?

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { widthChangeHandler?() }
    }

    override func mouseDown(with event: NSEvent) {
        if mouseDownHandler?(event) == true { return }
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { firstResponderHandler?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { firstResponderHandler?(false) }
        return resigned
    }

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
    /// 行の基本の高さ（折り返さない行の高さ。フォントの行の高さ + 4 ポイント。展開のボタンが収まるよう 20 ポイント以上）
    private(set) var rowHeight: CGFloat = 20
    /// フォントの行の高さ（折り返した行の間隔。T79）
    private(set) var lineHeight: CGFloat = 16
    /// 空白 1 つの本文の高さ（折り返した行の縦の位置を決める）
    private var spaceTextHeight: CGFloat = 16
    private(set) var textAttributes: [NSAttributedString.Key: Any] = [:]
    private(set) var numberAttributes: [NSAttributedString.Key: Any] = [:]

    // MARK: - 折り返し（T79。DF-20）

    /// 折り返す幅（本文の欄から左右の余白を引いた幅）。nil なら折り返さない
    private(set) var wrapWidth: CGFloat?
    /// 行ごとの本文の幅（旧側、新側）。欄に収まる行を Core Text を呼ばずに 1 行とする。差分ビューが内容を受けたときに渡す
    var lineWidths: (old: [CGFloat], new: [CGFloat]) = ([], []) {
        didSet { wrappedLines = [:] }
    }
    /// 欄に収まらない行の分け方（側と行番号ごと）。幅か内容が変わったら捨てる
    private var wrappedLines: [DiffLineReference: [Range<Int>]] = [:]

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
        lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: style.font))
        rowHeight = max(lineHeight + 4, 20)
        spaceTextHeight = NSAttributedString(string: " ", attributes: textAttributes).size().height
        wrappedLines = [:]
    }

    /// 折り返す幅を変える。変わったら覚えた分け方を捨てて true を返す
    @discardableResult
    func setWrapWidth(_ width: CGFloat?) -> Bool {
        guard width != wrapWidth else { return false }
        wrapWidth = width
        wrappedLines = [:]
        return true
    }

    /// 行の幅から決める折り返す幅。欄が狭すぎる（空白 4 つ分より狭い。配置の前など）ときは折り返さない
    func wrapWidth(inRowWidth width: CGFloat) -> CGFloat? {
        let available = textWidth(inRowWidth: width) - 4
        return available >= style.spaceWidth * 4 ? available : nil
    }

    /// 折り返した行が `count` 行の行の高さ
    func rowHeight(lineCount count: Int) -> CGFloat {
        rowHeight + CGFloat(max(count, 1) - 1) * lineHeight
    }

    /// 本文を折り返した行（UTF-16 の範囲）。折り返さないときと空の本文は 1 つ。
    /// `reference` があれば、欄に収まるかを行の幅で見積もり、収まらない行の分け方を覚える
    func visualLines(of text: String, reference: DiffLineReference?) -> [Range<Int>] {
        let length = text.utf16.count
        guard let wrapWidth, length > 0 else { return [0..<length] }
        guard let reference else {
            return Self.wrap(NSAttributedString(string: text, attributes: textAttributes), width: wrapWidth)
        }
        let widths = reference.side == .old ? lineWidths.old : lineWidths.new
        if widths.indices.contains(reference.line), widths[reference.line] + 1 <= wrapWidth {
            return [0..<length]
        }
        if let cached = wrappedLines[reference] { return cached }
        let lines = Self.wrap(NSAttributedString(string: text, attributes: textAttributes), width: wrapWidth)
        wrappedLines[reference] = lines
        return lines
    }

    func visualLines(for side: DiffLineSide) -> [Range<Int>] {
        visualLines(of: side.text, reference: side.reference)
    }

    /// 文字列を幅で折り返した行（UTF-16 の範囲）。単語の境目で分け、1 語が収まらなければ文字の境目で分ける。行末の空白は前の行に残す
    static func wrap(_ string: NSAttributedString, width: CGFloat) -> [Range<Int>] {
        let length = string.length
        guard length > 0 else { return [0..<0] }
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        let limit = Double(max(width, 1))
        var lines: [Range<Int>] = []
        var start = 0
        while start < length {
            var count = CTTypesetterSuggestLineBreak(typesetter, start, limit)
            if count <= 0 {
                count = max(CTTypesetterSuggestClusterBreak(typesetter, start, limit), 1)
            }
            count = min(count, length - start)
            lines.append(start..<(start + count))
            start += count
        }
        return lines
    }

    /// 文字の位置を含む折り返した行の番号。行の境目は次の行の先頭とし、本文の末尾は最後の行とする
    static func lineIndex(ofOffset offset: Int, in lines: [Range<Int>]) -> Int {
        lines.firstIndex { offset < $0.upperBound } ?? max(lines.count - 1, 0)
    }

    /// 本文の先頭の行を描く y（行のセルの上端から）。基本の高さの中で縦に中央にそろえる。
    /// 1 行の本文は本文そのもので測る（字体が代わる文字を含む行も、折り返さないときと同じ位置に描く）
    func textTop(of text: String, lineCount: Int) -> CGFloat {
        let height = lineCount > 1
            ? spaceTextHeight
            : NSAttributedString(string: text.isEmpty ? " " : text, attributes: textAttributes).size().height
        return (rowHeight - height) / 2
    }

    /// 折り返した行が占める縦の帯（行のセルの座標）。先頭の行は行の上端から、最後の行は行の下端まで
    func lineBand(_ index: Int, of text: String, lineCount: Int, in bounds: NSRect) -> (minY: CGFloat, maxY: CGFloat) {
        guard lineCount > 1 else { return (bounds.minY, bounds.maxY) }
        let top = bounds.minY + textTop(of: text, lineCount: lineCount)
        let minY = index == 0 ? bounds.minY : top + CGFloat(index) * lineHeight
        let maxY = index == lineCount - 1 ? bounds.maxY : top + CGFloat(index + 1) * lineHeight
        return (minY, maxY)
    }

    /// 行のセルの中の y（セルの上端から）にある折り返した行の番号
    func lineIndex(atY y: CGFloat, of text: String, lineCount: Int) -> Int {
        guard lineCount > 1 else { return 0 }
        let index = Int(floor((y - textTop(of: text, lineCount: lineCount)) / lineHeight))
        return min(max(index, 0), lineCount - 1)
    }

    /// 折り返した行の中の文字の位置（本文全体の UTF-16）の、その行の先頭からの x
    func x(ofOffset offset: Int, in text: String, line: Range<Int>) -> CGFloat {
        guard line.lowerBound > 0 || line.upperBound < text.utf16.count else { return x(ofOffset: offset, in: text) }
        return x(ofOffset: min(max(offset, line.lowerBound), line.upperBound) - line.lowerBound, in: Self.substring(of: text, line))
    }

    /// 折り返した行の先頭からの x にもっとも近い文字の境目（本文全体の UTF-16）
    func offset(atX x: CGFloat, in text: String, line: Range<Int>) -> Int {
        guard line.lowerBound > 0 || line.upperBound < text.utf16.count else { return offset(atX: x, in: text) }
        return line.lowerBound + offset(atX: x, in: Self.substring(of: text, line))
    }

    static func substring(of text: String, _ range: Range<Int>) -> String {
        (text as NSString).substring(with: NSRange(range))
    }

    /// 本文の欄の幅
    func textWidth(inRowWidth width: CGFloat) -> CGFloat {
        switch layout {
        case .sideBySide: max(width / 2 - numberWidth - markerWidth, 0)
        case .inline: max(width - numberWidth * 2 - markerWidth, 0)
        }
    }

    // MARK: - 文字の選択と位置（T45）

    /// 文字の選択。行が変わると差分ビューが外す
    var textSelection: DiffTextSelection?
    /// 表が最初の応答者か（選択の色を変える）
    var selectionIsActive = false

    var selectionColor: NSColor {
        selectionIsActive ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor
    }

    /// 列の本文の欄（クリップする範囲）。`bounds` は行のセルの範囲。インラインの右は空
    func textArea(_ column: DiffColumn, in bounds: NSRect) -> NSRect {
        let minX: CGFloat
        let maxX: CGFloat
        switch (layout, column) {
        case (.sideBySide, .left):
            minX = numberWidth + markerWidth
            maxX = bounds.width / 2
        case (.sideBySide, .right):
            minX = bounds.width / 2 + numberWidth + markerWidth
            maxX = bounds.width
        case (.inline, .left):
            minX = numberWidth * 2 + markerWidth
            maxX = bounds.width
        case (.inline, .right):
            return .zero
        }
        return NSRect(x: bounds.minX + minX, y: bounds.minY, width: max(maxX - minX, 0), height: bounds.height)
    }

    /// 列の本文を描き始める x（横のずれを引いたもの）
    func textOrigin(_ column: DiffColumn, in bounds: NSRect) -> CGFloat {
        textArea(column, in: bounds).minX + 2 - horizontalOffset
    }

    /// x の位置の列
    func column(atX x: CGFloat, width: CGFloat) -> DiffColumn {
        layout == .sideBySide && x >= width / 2 ? .right : .left
    }

    /// 本文の中の位置（UTF-16）の、本文の先頭からの x。描くときと同じ字体と段落の属性で Core Text に測らせる
    func x(ofOffset offset: Int, in text: String) -> CGFloat {
        guard offset > 0, !text.isEmpty else { return 0 }
        return CTLineGetOffsetForStringIndex(coreTextLine(for: text), min(offset, text.utf16.count), nil)
    }

    /// 本文の先頭からの x にもっとも近い文字の境目（UTF-16）
    func offset(atX x: CGFloat, in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let index = CTLineGetStringIndexForPosition(coreTextLine(for: text), CGPoint(x: x, y: 0))
        return index == kCFNotFound ? 0 : min(max(index, 0), text.utf16.count)
    }

    private func coreTextLine(for text: String) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: textAttributes))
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
    /// 本文の行（側と行番号）。折り返した行の分け方を覚えるのに使う（T79）。詰め行は nil
    var reference: DiffLineReference? = nil
}

/// 文脈・追加・削除・詰め行のセル。行番号、記号、本文を自分で描く（行ごとにビューを積まず、描画を軽くする）
final class DiffLineCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DiffLineCell")
    weak var context: DiffRenderContext?
    /// 設定したときの表の行の番号。展開で上に行が挿入されても読み直されないセルがあるので、描くときは `currentRow` を使う
    private(set) var row = -1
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

    func configure(row: Int, left: DiffLineSide?, right: DiffLineSide?, accessibilityLabel: String, context: DiffRenderContext) {
        self.row = row
        self.left = left
        self.right = right
        self.context = context
        setAccessibilityLabel(accessibilityLabel)
        needsDisplay = true
    }

    /// 表の今の行の番号（文字の選択を描く。T45）。表に載っていなければ設定したときの番号
    var currentRow: Int {
        var view = superview
        while let current = view, !(current is NSTableView) {
            view = current.superview
        }
        if let table = view as? NSTableView {
            let index = table.row(for: self)
            if index >= 0 { return index }
        }
        return row
    }

    /// 列に出している片側（詰め行は本文がないので nil）
    func side(in column: DiffColumn) -> DiffLineSide? {
        let side = column == .left ? left : right
        return side?.kind == .filler ? nil : side
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context else { return }
        switch context.layout {
        case .sideBySide:
            let half = bounds.width / 2
            drawSide(left, column: .left, in: NSRect(x: 0, y: 0, width: half, height: bounds.height), showsNewNumber: false, context: context)
            drawSide(right, column: .right, in: NSRect(x: half, y: 0, width: bounds.width - half, height: bounds.height), showsNewNumber: true, context: context)
            NSColor.separatorColor.setFill()
            NSRect(x: half - 0.5, y: 0, width: 1, height: bounds.height).fill()
        case .inline:
            drawInline(left, context: context)
        }
    }

    /// 本文の範囲（UTF-16）の矩形（セルの座標）。折り返した行ごとに 1 つ。検索の印に使う（T45、T79）
    func rects(forCharacters range: Range<Int>, in column: DiffColumn) -> [NSRect] {
        guard let context, let side = side(in: column) else { return [] }
        let origin = context.textOrigin(column, in: bounds)
        let lines = context.visualLines(for: side)
        let first = DiffRenderContext.lineIndex(ofOffset: range.lowerBound, in: lines)
        var rects: [NSRect] = []
        for index in first..<lines.count {
            let line = lines[index]
            if index > first, range.upperBound <= line.lowerBound { break }
            let lower = max(range.lowerBound, line.lowerBound)
            let upper = min(range.upperBound, line.upperBound)
            let minX = origin + context.x(ofOffset: lower, in: side.text, line: line)
            let maxX = origin + context.x(ofOffset: max(upper, lower), in: side.text, line: line)
            let band = context.lineBand(index, of: side.text, lineCount: lines.count, in: bounds)
            rects.append(NSRect(x: minX, y: band.minY, width: max(maxX - minX, 1), height: band.maxY - band.minY))
        }
        return rects
    }

    /// 本文の範囲だけを描く（検索の印の中に文字を描く。T45）
    func drawCharacters(_ range: Range<Int>, in column: DiffColumn) {
        guard let context, let side = side(in: column) else { return }
        let area = context.textArea(column, in: bounds)
        for rect in rects(forCharacters: range, in: column) {
            NSGraphicsContext.saveGraphicsState()
            rect.intersection(area).clip()
            drawLines(of: side, column: column, context: context)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawSide(_ side: DiffLineSide?, column: DiffColumn, in rect: NSRect, showsNewNumber: Bool, context: DiffRenderContext) {
        guard let side else { return }
        if side.kind == .filler {
            drawFiller(in: rect)
            return
        }
        if let background = DiffPresentation.background(for: side.kind, increasedContrast: context.displayOptions.increasedContrast) {
            background.setFill()
            rect.fill()
        }
        // 行番号と記号は先頭の行の高さに置く（折り返した行。T79）
        let number = DiffPresentation.lineNumber(showsNewNumber ? side.newNumber : side.oldNumber)
        drawNumber(number, in: NSRect(x: rect.minX, y: rect.minY, width: context.numberWidth, height: context.rowHeight), context: context)
        let markerRect = NSRect(x: rect.minX + context.numberWidth, y: rect.minY, width: context.markerWidth, height: context.rowHeight)
        drawMarker(side.kind, in: markerRect, context: context)
        drawSelection(side, column: column, context: context)
        drawText(side, column: column, context: context)
    }

    private func drawInline(_ side: DiffLineSide?, context: DiffRenderContext) {
        guard let side else { return }
        if let background = DiffPresentation.background(for: side.kind, increasedContrast: context.displayOptions.increasedContrast) {
            background.setFill()
            bounds.fill()
        }
        let width = context.numberWidth
        let height = context.rowHeight
        drawNumber(DiffPresentation.lineNumber(side.oldNumber), in: NSRect(x: 0, y: 0, width: width, height: height), context: context)
        drawNumber(DiffPresentation.lineNumber(side.newNumber), in: NSRect(x: width, y: 0, width: width, height: height), context: context)
        let markerRect = NSRect(x: width * 2, y: 0, width: context.markerWidth, height: height)
        drawMarker(side.kind, in: markerRect, context: context)
        drawSelection(side, column: .left, context: context)
        drawText(side, column: .left, context: context)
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

    private func drawText(_ side: DiffLineSide, column: DiffColumn, context: DiffRenderContext) {
        let area = context.textArea(column, in: bounds)
        guard !side.text.isEmpty, area.width > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: area).addClip()
        drawLines(of: side, column: column, context: context)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 本文を折り返した行ごとに描く（T79）。折り返さなければ 1 行
    private func drawLines(of side: DiffLineSide, column: DiffColumn, context: DiffRenderContext) {
        let attributed = context.attributedText(for: side)
        let lines = context.visualLines(for: side)
        let x = context.textOrigin(column, in: bounds)
        let top = bounds.minY + context.textTop(of: side.text, lineCount: lines.count)
        guard lines.count > 1 else {
            attributed.draw(at: NSPoint(x: x, y: top))
            return
        }
        for (index, line) in lines.enumerated() {
            let y = top + CGFloat(index) * context.lineHeight
            guard y < bounds.maxY, y + context.lineHeight > bounds.minY else { continue }
            attributed.attributedSubstring(from: NSRange(line)).draw(at: NSPoint(x: x, y: y))
        }
    }

    /// 文字の選択（T45）。本文の下に、折り返した行ごとに塗る。次の行へ続く選択と、改行まで選んだ行は列の右端まで塗る
    private func drawSelection(_ side: DiffLineSide, column: DiffColumn, context: DiffRenderContext) {
        guard let selection = context.textSelection, selection.column == column,
              let selected = selection.range(inRow: currentRow, length: side.text.utf16.count) else { return }
        let area = context.textArea(column, in: bounds)
        let origin = context.textOrigin(column, in: bounds)
        let lines = context.visualLines(for: side)
        context.selectionColor.setFill()
        for (index, line) in lines.enumerated() {
            let isLast = index == lines.count - 1
            let lower = max(selected.range.lowerBound, line.lowerBound)
            // 行の境目の位置は次の行の先頭なので、最後でない行はその行の中で始まる選択だけを塗る
            guard isLast ? lower <= line.upperBound : lower < line.upperBound else { continue }
            let continues = isLast ? selected.includesLineBreak : selected.range.upperBound > line.upperBound
            let upper = min(selected.range.upperBound, line.upperBound)
            guard continues || lower < upper else { continue }
            let minX = origin + context.x(ofOffset: lower, in: side.text, line: line)
            let maxX = continues ? area.maxX : origin + context.x(ofOffset: upper, in: side.text, line: line)
            let band = context.lineBand(index, of: side.text, lineCount: lines.count, in: bounds)
            let rect = NSRect(x: minX, y: band.minY, width: maxX - minX, height: band.maxY - band.minY).intersection(area)
            if !rect.isEmpty { rect.fill() }
        }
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

/// ファイル見出しとハンク見出しのセル。ハンク見出しには、選んだ変更の操作のボタン（T46）を右端に置く
final class DiffHeaderCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DiffHeaderCell")
    let label = NSTextField(labelWithString: "")
    /// ハンクの操作のボタン（出していないものは隠す）
    private(set) var operationButtons: [DiffLineOperation: NSButton] = [:]
    private let buttonStack = NSStackView()
    /// ボタンを押した
    var operationHandler: ((DiffLineOperation) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.setAccessibilityElement(false)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label

        buttonStack.orientation = .horizontal
        buttonStack.spacing = 4
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        for operation in DiffLineOperation.allCases {
            let title = DiffLineOperationPresentation.hunkButtonTitle(operation)
            let button = NSButton(title: title, target: self, action: #selector(buttonPressed(_:)))
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .preferredFont(forTextStyle: .subheadline)
            button.toolTip = DiffLineOperationPresentation.hunkButtonHelp(operation)
            button.setAccessibilityLabel(title)
            button.setAccessibilityIdentifier(Self.buttonIdentifier(operation))
            button.tag = DiffLineOperation.allCases.firstIndex(of: operation) ?? 0
            button.isHidden = true
            operationButtons[operation] = button
            buttonStack.addArrangedSubview(button)
        }
        addSubview(buttonStack)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: buttonStack.leadingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            buttonStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            buttonStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// - Parameters:
    ///   - operations: 出す操作（ハンク見出しだけ。ファイル見出しでは空）
    ///   - operationsEnabled: ボタンを押せるか（ほかの操作が動いている間は押せない）
    ///   - style: ボタンの題の種類（ターンの差分は採否。T73）
    func configure(
        text: String, font: NSFont, color: NSColor, accessibilityLabel: String,
        operations: [DiffLineOperation] = [], operationsEnabled: Bool = true, style: DiffLineOperationStyle = .git
    ) {
        label.stringValue = text
        label.font = font
        label.textColor = color
        setAccessibilityLabel(accessibilityLabel)
        for (operation, button) in operationButtons {
            button.isHidden = !operations.contains(operation)
            button.isEnabled = operationsEnabled
            let title = DiffLineOperationPresentation.hunkButtonTitle(operation, style: style)
            if button.title != title {
                button.title = title
                button.setAccessibilityLabel(title)
            }
            button.toolTip = DiffLineOperationPresentation.hunkButtonHelp(operation, style: style)
        }
        if operations.isEmpty {
            operationHandler = nil
        }
    }

    /// UI テストで探すためのボタンの識別子（`diff-hunk-stage` など）
    static func buttonIdentifier(_ operation: DiffLineOperation) -> String {
        switch operation {
        case .stage: "diff-hunk-stage"
        case .unstage: "diff-hunk-unstage"
        case .discard: "diff-hunk-discard"
        }
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        operationHandler?(DiffLineOperation.allCases[sender.tag])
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
