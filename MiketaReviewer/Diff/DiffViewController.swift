import AppKit
import DiffCore

/// 差分ビュー（T42。設計書 8.2。仕様 DF-01、DF-04、DF-05、DF-07、NFR-02、NFR-09）。
///
/// 行モデル（`DiffRowBuilder`）を、1 列の view-based の `NSTableView` で描く。並列表示の左右は行のセルの中で半分ずつに描く。
/// 本文は折り返さず、表の下の横のスクローラと横向きのスクロールで、左右の本文を同じ量だけずらす（計画 2 の K13）。
/// 中央のタブに載せるのは T43
final class DiffViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    static let tableAccessibilityIdentifier = "diff-table"

    private(set) var content: DiffViewContent
    /// 変更の前後に見せる行の数
    let contextLineCount: Int
    /// 組み立てた行
    private(set) var rows: DiffRows
    private var expansions = DiffExpansions()
    let renderContext: DiffRenderContext

    let tableView = DiffTableView()
    let scrollView = NSScrollView()
    /// 本文のずれを示す横のスクローラ
    let horizontalScroller = NSScroller()
    /// もっとも長い行の幅（ポイント）
    private var widestTextWidth: CGFloat
    private var displayOptionsObserver: (any NSObjectProtocol)?

    var layout: DiffLayout {
        get { renderContext.layout }
        set { setLayout(newValue) }
    }

    init(content: DiffViewContent, layout: DiffLayout = .sideBySide, context: Int = 3, style: EditorTextStyle) {
        self.content = content
        contextLineCount = context
        rows = DiffRowBuilder.rows(for: content.diff, layout: layout, context: context)
        renderContext = DiffRenderContext(
            layout: layout,
            style: style,
            displayOptions: .current,
            lineCount: max(content.oldLines.count, content.newLines.count)
        )
        widestTextWidth = Self.widestTextWidth(of: content, style: style)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        if let displayOptionsObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver)
        }
    }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diff"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.rowHeight = renderContext.rowHeight
        tableView.usesAutomaticRowHeights = false
        tableView.intercellSpacing = .zero
        tableView.gridStyleMask = []
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.backgroundColor = .textBackgroundColor
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(String(localized: "Diff", comment: "Accessibility label of the table that shows a diff"))
        tableView.setAccessibilityIdentifier(Self.tableAccessibilityIdentifier)
        tableView.horizontalScrollHandler = { [weak self] delta in
            self?.scrollHorizontally(by: -delta)
        }

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        horizontalScroller.translatesAutoresizingMaskIntoConstraints = false
        horizontalScroller.scrollerStyle = .legacy
        horizontalScroller.controlSize = .small
        horizontalScroller.target = self
        horizontalScroller.action = #selector(horizontalScrollerChanged(_:))
        horizontalScroller.isEnabled = true
        horizontalScroller.setAccessibilityLabel(String(localized: "Horizontal Position", comment: "Accessibility label of the horizontal scroller under a diff"))

        let container = NSView()
        container.addSubview(scrollView)
        container.addSubview(horizontalScroller)
        let scrollerHeight = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: horizontalScroller.topAnchor),
            horizontalScroller.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            horizontalScroller.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            horizontalScroller.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            horizontalScroller.heightAnchor.constraint(equalToConstant: scrollerHeight),
        ])
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.reloadData()
        displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayOptionsDidChange(.current) }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateHorizontalScroller()
    }

    // MARK: - 表示の設定（DF-07）

    /// 「コントラストを上げる」「カラーで区別しない」が変わった。見えている行を描き直す
    func displayOptionsDidChange(_ options: DiffPresentation.DisplayOptions) {
        guard options != renderContext.displayOptions else { return }
        renderContext.displayOptions = options
        redrawVisibleRows()
    }

    private func redrawVisibleRows() {
        guard isViewLoaded else { return }
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) {
            tableView.view(atColumn: 0, row: row, makeIfNecessary: false)?.needsDisplay = true
        }
    }

    // MARK: - 横スクロール（K13）

    /// もっとも長い行の幅（ポイント）。横スクロールの範囲に使う。
    /// ASCII だけの行は等幅のフォントなので、桁数（タブを展開したもの）と空白の幅で求める。ほかの文字（全角の文字など）を
    /// 含む行は空白の幅と同じとは限らないので、描くときと同じフォントと段落の属性で測る
    static func widestTextWidth(of content: DiffViewContent, style: EditorTextStyle) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: style.font, .paragraphStyle: style.paragraphStyle]
        var widest: CGFloat = 0
        for lines in [content.oldLines, content.newLines] {
            for line in lines {
                let width = line.utf8.allSatisfy { $0 < 0x80 }
                    ? CGFloat(DiffViewContent.columnCount(of: line, tabWidth: style.tabWidth)) * style.spaceWidth
                    : ceil(NSAttributedString(string: line, attributes: attributes).size().width)
                widest = max(widest, width)
            }
        }
        return widest
    }

    /// 本文のずれの上限
    var maximumHorizontalOffset: CGFloat {
        let contentWidth = widestTextWidth + 8
        return max(contentWidth - renderContext.textWidth(inRowWidth: tableView.bounds.width), 0)
    }

    /// 本文を `delta` だけずらす（正なら左へ。行の先の方を見せる）
    func scrollHorizontally(by delta: CGFloat) {
        setHorizontalOffset(renderContext.horizontalOffset + delta)
    }

    func setHorizontalOffset(_ offset: CGFloat) {
        let clamped = min(max(offset, 0), maximumHorizontalOffset)
        guard clamped != renderContext.horizontalOffset else { return }
        renderContext.horizontalOffset = clamped
        updateHorizontalScroller()
        redrawVisibleRows()
    }

    private func updateHorizontalScroller() {
        let maximum = maximumHorizontalOffset
        if renderContext.horizontalOffset > maximum {
            renderContext.horizontalOffset = maximum
            redrawVisibleRows()
        }
        horizontalScroller.isHidden = maximum <= 0
        let visible = renderContext.textWidth(inRowWidth: tableView.bounds.width)
        horizontalScroller.knobProportion = maximum > 0 ? visible / (visible + maximum) : 1
        horizontalScroller.doubleValue = maximum > 0 ? Double(renderContext.horizontalOffset / maximum) : 0
    }

    @objc private func horizontalScrollerChanged(_ sender: NSScroller) {
        let page = renderContext.textWidth(inRowWidth: tableView.bounds.width) * 0.9
        switch sender.hitPart {
        case .decrementPage:
            scrollHorizontally(by: -page)
        case .incrementPage:
            scrollHorizontally(by: page)
        default:
            setHorizontalOffset(CGFloat(sender.doubleValue) * maximumHorizontalOffset)
        }
    }

    // MARK: - 展開（DF-04）

    /// 折りたたみを展開する。行の識別子の差から、消えた行を削除し、増えた行を挿入する（表を作り直さない）
    func expand(_ gap: DiffGap, _ direction: DiffExpansionDirection) {
        expansions.expand(gap, direction)
        apply(DiffRowBuilder.rows(for: content.diff, layout: layout, context: contextLineCount, expansions: expansions))
    }

    /// 新しい行を差で当てる。識別子が同じで内容の変わった行（折りたたみ、ハンク見出し）は、その行だけ読み直す
    private func apply(_ newRows: DiffRows) {
        let oldRows = rows
        rows = newRows
        guard isViewLoaded else { return }
        let difference = newRows.rows.map(\.id).difference(from: oldRows.rows.map(\.id))
        tableView.beginUpdates()
        for change in difference.removals.reversed() {
            if case .remove(let offset, _, _) = change {
                tableView.removeRows(at: IndexSet(integer: offset), withAnimation: [])
            }
        }
        for change in difference.insertions {
            if case .insert(let offset, _, _) = change {
                tableView.insertRows(at: IndexSet(integer: offset), withAnimation: [])
            }
        }
        tableView.endUpdates()

        let previous = Dictionary(oldRows.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = IndexSet(newRows.rows.indices.filter { index in
            let row = newRows.rows[index]
            return previous[row.id].map { $0 != row } ?? false
        })
        if !changed.isEmpty {
            tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
        }
    }

    // MARK: - 内容の置き換え（T43）

    /// 計算し直した内容に置き換える。レイアウトはそのままにし、見ていた行の近くを見せたままにする。
    /// 展開の状態は前の差分の領域に結び付くので捨てる
    func update(content newContent: DiffViewContent) {
        let anchor = isViewLoaded ? visibleAnchor() : nil
        content = newContent
        expansions = DiffExpansions()
        widestTextWidth = Self.widestTextWidth(of: newContent, style: renderContext.style)
        renderContext.update(lineCount: max(newContent.oldLines.count, newContent.newLines.count))
        rows = DiffRowBuilder.rows(for: newContent.diff, layout: layout, context: contextLineCount, expansions: expansions)
        guard isViewLoaded else { return }
        tableView.reloadData()
        updateHorizontalScroller()
        if let anchor {
            restore(anchor)
        }
    }

    // MARK: - レイアウトの切り替え（DF-01）

    private func setLayout(_ newLayout: DiffLayout) {
        guard newLayout != renderContext.layout else { return }
        let anchor = isViewLoaded ? visibleAnchor() : nil
        renderContext.layout = newLayout
        rows = DiffRowBuilder.rows(for: content.diff, layout: newLayout, context: contextLineCount, expansions: expansions)
        guard isViewLoaded else { return }
        tableView.reloadData()
        updateHorizontalScroller()
        if let anchor {
            restore(anchor)
        }
    }

    /// 見えている先頭の行の行番号と、見える範囲の上端からのずれ
    struct VisibleAnchor: Equatable {
        var old: Int?
        var new: Int?
        var offset: CGFloat
    }

    func visibleAnchor() -> VisibleAnchor? {
        let visibleRect = tableView.visibleRect
        let visible = tableView.rows(in: visibleRect)
        guard visible.length > 0 else { return nil }
        // 見出しと折りたたみの行は飛ばし、最初の内容の行を基準にする
        for index in visible.location..<min(visible.location + visible.length, rows.rows.count) {
            let lines = Self.lines(of: rows.rows[index])
            guard lines.old != nil || lines.new != nil else { continue }
            return VisibleAnchor(old: lines.old, new: lines.new, offset: tableView.rect(ofRow: index).minY - visibleRect.minY)
        }
        return nil
    }

    /// 見ていた行を探して同じ位置に戻す。新側の行番号を表全体から先に探し、なければ旧側で探す
    /// （インラインでは削除の行が追加の行より前に並ぶので、行ごとに両側を見ると旧側に当たってしまう）
    private func restore(_ anchor: VisibleAnchor) {
        guard let target = Self.anchorRow(anchor, in: rows.rows) else { return }
        let y = max(tableView.rect(ofRow: target).minY - anchor.offset, 0)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    static func anchorRow(_ anchor: VisibleAnchor, in rows: [DiffRow]) -> Int? {
        if let new = anchor.new, let index = rows.firstIndex(where: { lines(of: $0).new == new }) {
            return index
        }
        if let old = anchor.old {
            return rows.firstIndex { lines(of: $0).old == old }
        }
        return nil
    }

    /// 行が表す旧側と新側の行番号
    static func lines(of row: DiffRow) -> (old: Int?, new: Int?) {
        switch row {
        case .context(let old, let new): (old, new)
        case .removed(let old): (old, nil)
        case .added(let new): (nil, new)
        case .pair(let old, let new): (old, new)
        case .fileHeader, .collapsed, .hunkHeader: (nil, nil)
        }
    }

    // MARK: - コマンド

    /// 表示 > 差分をインラインで表示／並べて表示、ツールバーの「差分のレイアウト」
    @objc func toggleDiffLayout(_ sender: Any?) {
        layout = layout == .sideBySide ? .inline : .sideBySide
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleDiffLayout(_:)) {
            menuItem.title = DiffPresentation.toggleLayoutTitle(current: layout)
            return true
        }
        return false
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.action == #selector(toggleDiffLayout(_:)) {
            item.toolTip = DiffPresentation.toggleLayoutTitle(current: layout)
            return true
        }
        return false
    }

    // MARK: - 表のデータソースとデリゲート

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let diffRow = rows.rows[row]
        let label = accessibilityLabel(for: diffRow)
        switch diffRow {
        case .fileHeader:
            let cell = headerCell()
            cell.configure(text: content.title, font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold), color: .labelColor, accessibilityLabel: label)
            return cell
        case .hunkHeader(let hunk):
            let cell = headerCell()
            cell.configure(text: hunk.header, font: renderContext.style.font, color: .secondaryLabelColor, accessibilityLabel: label)
            return cell
        case .collapsed(let gap):
            let cell = tableView.makeView(withIdentifier: DiffCollapsedCellView.reuseIdentifier, owner: self) as? DiffCollapsedCellView
                ?? DiffCollapsedCellView(frame: .zero)
            let changeCount = content.diff.lines.changes.count
            cell.configure(count: gap.old.count, showsUp: gap.region < changeCount, showsDown: gap.region > 0)
            cell.expandHandler = { [weak self] direction in self?.expand(gap, direction) }
            return cell
        case .context, .removed, .added, .pair:
            let cell = tableView.makeView(withIdentifier: DiffLineCellView.reuseIdentifier, owner: self) as? DiffLineCellView
                ?? DiffLineCellView(frame: .zero)
            let (left, right) = sides(of: diffRow)
            cell.configure(left: left, right: right, accessibilityLabel: label, context: renderContext)
            return cell
        }
    }

    private func headerCell() -> DiffHeaderCellView {
        tableView.makeView(withIdentifier: DiffHeaderCellView.reuseIdentifier, owner: self) as? DiffHeaderCellView
            ?? DiffHeaderCellView(frame: .zero)
    }

    /// 見出しと折りたたみの行は選べない（行範囲の選択は内容の行だけ。T46）
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        let lines = Self.lines(of: rows.rows[row])
        return lines.old != nil || lines.new != nil
    }

    /// 行の読み上げのラベル
    func accessibilityLabel(for row: DiffRow) -> String {
        DiffPresentation.accessibilityLabel(
            for: row,
            title: content.title,
            oldText: { [content] in content.oldLines[$0] },
            newText: { [content] in content.newLines[$0] },
            oldLineWithoutBreak: rows.oldLineWithoutBreak,
            newLineWithoutBreak: rows.newLineWithoutBreak
        )
    }

    /// 行の片側（並列）か全体（インライン。`left` だけ）
    func sides(of row: DiffRow) -> (DiffLineSide?, DiffLineSide?) {
        switch row {
        case .context(let old, let new):
            let text = content.newLines[new]
            if layout == .inline {
                return (DiffLineSide(kind: .context, oldNumber: old, newNumber: new, text: text), nil)
            }
            return (
                DiffLineSide(kind: .context, oldNumber: old, newNumber: new, text: content.oldLines[old]),
                DiffLineSide(kind: .context, oldNumber: old, newNumber: new, text: text)
            )
        case .removed(let old):
            return (DiffLineSide(kind: .removed, oldNumber: old, newNumber: nil, text: content.oldLines[old]), nil)
        case .added(let new):
            return (DiffLineSide(kind: .added, oldNumber: nil, newNumber: new, text: content.newLines[new]), nil)
        case .pair(let old, let new):
            let left = old.map { DiffLineSide(kind: .removed, oldNumber: $0, newNumber: nil, text: content.oldLines[$0]) }
                ?? DiffLineSide(kind: .filler, oldNumber: nil, newNumber: nil, text: "")
            let right = new.map { DiffLineSide(kind: .added, oldNumber: nil, newNumber: $0, text: content.newLines[$0]) }
                ?? DiffLineSide(kind: .filler, oldNumber: nil, newNumber: nil, text: "")
            return (left, right)
        case .fileHeader, .collapsed, .hunkHeader:
            return (nil, nil)
        }
    }
}
