import AppKit
import DiffCore
import SyntaxKit
import WorkspaceKit

/// 差分ビュー（T42。設計書 8.2。仕様 DF-01、DF-04、DF-05、DF-07、NFR-02、NFR-09）。
///
/// 行モデル（`DiffRowBuilder`）を、1 列の view-based の `NSTableView` で描く。並列表示の左右は行のセルの中で半分ずつに描く。
/// 折り返さないときは、表の下の横のスクローラと横向きのスクロールで、左右の本文を同じ量だけずらす（計画 2 の K13）。
/// 折り返すときは、行の高さを折り返した行の数に合わせる（T79。DF-20）。
/// 中央のタブに載せるのは T43。シンタックスハイライトと行内差分の強調（T44）は `DiffDecorations` が見えている行の分だけ求める。
/// 変更の移動、文字の選択とコピー、検索、スクローラの横の変更の印（T45）もここで持つ
final class DiffViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation, NSToolbarItemValidation {
    static let tableAccessibilityIdentifier = "diff-table"

    private(set) var content: DiffViewContent
    /// 変更の前後に見せる行の数（設定は T52。SET-04）。変えると展開を捨てて組み立て直し、見ていた行の近くを見せたままにする
    var contextLineCount: Int {
        didSet {
            guard contextLineCount != oldValue else { return }
            contextLineCountDidChange()
        }
    }
    /// この変更（`LineDiff.changes` の番号）だけを見せる（ガターの変更マーカーのポップオーバー。T50）。
    /// nil ならファイル全体（見出しと折りたたみの行を含む）
    let focusedChange: Int?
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
    private var boundsObserver: (any NSObjectProtocol)?
    /// 言語（ファイル名から決める。nil ならハイライトしない）。名前の変更で変わったら、飾りを作り直す
    var language: LanguageID? {
        didSet {
            guard language != oldValue else { return }
            rebuildDecorations()
        }
    }
    private let highlighter: any SyntaxHighlighting
    private let inlineDiffer: DiffDecorations.InlineDiffing
    /// 行の飾り（T44）。内容を置き換えると作り直す
    private(set) var decorations: DiffDecorations
    /// 検索（T45）
    let textFinder = NSTextFinder()
    private(set) lazy var findClient = DiffFindClient(controller: self)
    /// スクローラの横の変更の印（T45）
    let changeOverview = DiffChangeOverviewView()
    /// 最後にクリックした列。行の選択をコピーするときの列にする（T45）
    var lastClickedColumn: DiffColumn?
    /// 配置する前に頼まれた変更の行。最初の配置の後にスクロールする
    var pendingRevealRows: Range<Int>?
    /// 表の幅が変わったので、次の配置の後に折り返す幅を決め直す（T79）
    private var wrapWidthNeedsUpdate = false
    /// ハンク見出しのボタンとコンテキストメニューに出す操作（T46）。差分のタブが前提から決める。空なら出さない
    private(set) var lineOperations: [DiffLineOperation] = []
    /// 操作のボタンを押せるか（ほかの操作が動いている間と、前提がないときは押せない）
    private(set) var lineOperationsEnabled = true
    /// ハンク見出しのボタンの題の種類（ターンの差分は採否。T73）
    private(set) var lineOperationStyle: DiffLineOperationStyle = .git
    /// 操作の受け手（差分のタブ）
    weak var lineOperationDelegate: (any DiffLineOperationDelegate)?

    // レビューコメント（T71。`DiffViewController+Comments`）
    /// コメントの受け手（差分のタブ）
    weak var commentDelegate: (any DiffCommentDelegate)?
    /// コメントを付けられるか（差分のタブが決める）。付けられなければコンテキストメニューに項目を出さない
    var commentsEnabled = false {
        didSet {
            guard commentsEnabled != oldValue else { return }
            updateTableMenu()
        }
    }
    /// 出しているコメント（作った順）
    var commentItems: [DiffCommentItem] = []
    /// 書き始めたばかりのコメント（識別子 0）
    var commentComposer: DiffCommentItem?
    /// 書いている状態のコメントの入力（識別子ごと）。ここにあるコメントは入力欄を出す
    var commentDrafts: [Int: String] = [:]
    /// 測ったコメントの行の高さ（識別子ごと）。幅か内容が変わったら捨てる
    var commentHeights: [Int: CGFloat] = [:]
    /// 高さを測ったときの表の幅
    var commentLayoutWidth: CGFloat = 0
    /// コンテキストメニューを開いた列
    var contextMenuColumn: DiffColumn?

    /// 文字の選択（T45）
    var textSelection: DiffTextSelection? { renderContext.textSelection }

    /// 出す操作と、押せるかを変える（T46）。見えているハンク見出しを描き直す。操作もコメントもなければコンテキストメニューを出さない
    func setLineOperations(_ operations: [DiffLineOperation], enabled: Bool, style: DiffLineOperationStyle = .git) {
        guard operations != lineOperations || enabled != lineOperationsEnabled || style != lineOperationStyle else { return }
        lineOperations = operations
        lineOperationsEnabled = enabled
        lineOperationStyle = style
        updateTableMenu()
        guard let visible = visibleRowRange else { return }
        let headers = IndexSet(visible.filter { if case .hunkHeader = rows.rows[$0] { true } else { false } })
        if !headers.isEmpty {
            tableView.reloadData(forRowIndexes: headers, columnIndexes: IndexSet(integer: 0))
        }
    }

    /// 行内差分の粒度（設定は T52。SET-04）
    var inlineGranularity: InlineGranularity {
        get { decorations.inlineOptions.granularity }
        set { decorations.inlineOptions.granularity = newValue }
    }

    var layout: DiffLayout {
        get { renderContext.layout }
        set { setLayout(newValue) }
    }

    /// 折り返すか（T79。DF-20）。設定の値か、表示メニューで切り替えた値
    private(set) var wrapsLines: Bool
    /// 表示メニューの「行を折り返す」で切り替えた値。nil なら設定に従う
    private(set) var wrapsLinesOverride: Bool?
    /// 設定の折り返し（SET-03）。表示メニューで切り替えていなければ当てる
    var settingsWrapsLines: Bool {
        didSet {
            guard wrapsLinesOverride == nil else { return }
            setWrapsLines(settingsWrapsLines)
        }
    }

    init(
        content: DiffViewContent,
        layout: DiffLayout = .sideBySide,
        context: Int = 3,
        focusedChange: Int? = nil,
        style: EditorTextStyle,
        wrapsLines: Bool = false,
        language: LanguageID? = nil,
        inlineOptions: InlineDiffOptions = .init(),
        highlighter: any SyntaxHighlighting = SyntaxHighlighter(),
        inlineDiffer: @escaping DiffDecorations.InlineDiffing = { old, new, options in
            try await InlineDiffer.diff(old: old, new: new, options: options)
        }
    ) {
        self.content = content
        contextLineCount = context
        self.focusedChange = focusedChange
        self.wrapsLines = wrapsLines
        settingsWrapsLines = wrapsLines
        self.language = language
        self.highlighter = highlighter
        self.inlineDiffer = inlineDiffer
        decorations = DiffDecorations(
            content: content, language: language, inlineOptions: inlineOptions, highlighter: highlighter, inlineDiffer: inlineDiffer
        )
        rows = Self.makeRows(for: content.diff, layout: layout, context: context, focusedChange: focusedChange, expansions: DiffExpansions())
        renderContext = DiffRenderContext(
            layout: layout,
            style: style,
            displayOptions: .current,
            lineCount: max(content.oldLines.count, content.newLines.count)
        )
        let widths = Self.lineWidths(of: content, style: style)
        renderContext.lineWidths = widths
        widestTextWidth = Self.widest(widths)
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
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
        decorations.cancel()
        textFinder.client = nil
        textFinder.findBarContainer = nil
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
        tableView.mouseDownHandler = { [weak self] event in
            self?.handleMouseDown(event) ?? false
        }
        tableView.widthChangeHandler = { [weak self] in
            self?.tableWidthDidChange()
            self?.tableWidthDidChangeForWrapping()
        }
        tableView.firstResponderHandler = { [weak self] isFirstResponder in
            guard let self else { return }
            self.renderContext.selectionIsActive = isFirstResponder
            if self.renderContext.textSelection != nil {
                self.redrawVisibleRows()
            }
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

        changeOverview.translatesAutoresizingMaskIntoConstraints = false
        changeOverview.clickHandler = { [weak self] fraction in
            self?.scrollToFraction(fraction)
        }

        let container = NSView()
        container.addSubview(scrollView)
        container.addSubview(changeOverview)
        container.addSubview(horizontalScroller)
        let scrollerHeight = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: changeOverview.leadingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: horizontalScroller.topAnchor),
            changeOverview.topAnchor.constraint(equalTo: container.topAnchor),
            changeOverview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            changeOverview.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            changeOverview.widthAnchor.constraint(equalToConstant: DiffChangeOverviewView.width),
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
        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.requestVisibleDecorations()
                self?.textFinder.findIndicatorNeedsUpdate = true
            }
        }
        observeDecorations()
        textFinder.client = findClient
        textFinder.findBarContainer = scrollView
        textFinder.isIncrementalSearchingEnabled = true
        textFinder.incrementalSearchingShouldDimContentView = false
        updateChangeOverview()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if wrapWidthNeedsUpdate {
            wrapWidthNeedsUpdate = false
            wrapWidthMayHaveChanged()
        }
        updateHorizontalScroller()
        requestVisibleDecorations()
        if let rows = pendingRevealRows, scrollView.contentView.bounds.height > 0 {
            pendingRevealRows = nil
            scrollToReveal(rows)
        }
    }

    // MARK: - 行の飾り（T44）

    private func observeDecorations() {
        decorations.onChange = { [weak self] old, new in
            self?.decorationsDidChange(old: old, new: new)
        }
    }

    /// 今の内容と言語で飾りを作り直す（行内差分の求め方は引き継ぐ）
    private func replaceDecorations() {
        let options = decorations.inlineOptions
        decorations.cancel()
        decorations = DiffDecorations(
            content: content, language: language, inlineOptions: options, highlighter: highlighter, inlineDiffer: inlineDiffer
        )
        if isViewLoaded {
            observeDecorations()
        }
    }

    /// 言語が変わった。飾りを作り直し、見えている行を描き直してから求め直す
    private func rebuildDecorations() {
        replaceDecorations()
        guard isViewLoaded else { return }
        let visible = tableView.rows(in: tableView.visibleRect)
        if visible.length > 0 {
            tableView.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<min(visible.location + visible.length, rows.rows.count)), columnIndexes: IndexSet(integer: 0))
        }
        requestVisibleDecorations()
    }

    /// 見えている行の範囲を飾りに渡す（スクロール、大きさの変化、展開、レイアウトの切り替え、内容の置き換えの後）
    func requestVisibleDecorations() {
        guard isViewLoaded else { return }
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let end = min(visible.location + visible.length, rows.rows.count)
        guard visible.location < end else { return }
        let lines = DiffDecorations.visibleLines(of: rows.rows[visible.location..<end])
        decorations.requestVisible(old: lines.old, new: lines.new)
    }

    /// 飾りが届いた行のうち、見えている行を読み直す
    private func decorationsDidChange(old: IndexSet, new: IndexSet) {
        guard isViewLoaded else { return }
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let end = min(visible.location + visible.length, rows.rows.count)
        var affected = IndexSet()
        for index in visible.location..<max(end, visible.location) {
            let lines = Self.lines(of: rows.rows[index])
            if lines.old.map(old.contains) == true || lines.new.map(new.contains) == true {
                affected.insert(index)
            }
        }
        if !affected.isEmpty {
            tableView.reloadData(forRowIndexes: affected, columnIndexes: IndexSet(integer: 0))
        }
    }

    // MARK: - 表示の設定（DF-07）

    /// 「コントラストを上げる」「カラーで区別しない」が変わった。見えている行を描き直す
    func displayOptionsDidChange(_ options: DiffPresentation.DisplayOptions) {
        guard options != renderContext.displayOptions else { return }
        renderContext.displayOptions = options
        redrawVisibleRows()
    }

    func redrawVisibleRows() {
        guard isViewLoaded else { return }
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) {
            tableView.view(atColumn: 0, row: row, makeIfNecessary: false)?.needsDisplay = true
        }
    }

    // MARK: - 横スクロール（K13）

    /// もっとも長い行の幅（ポイント）。横スクロールの範囲に使う
    static func widestTextWidth(of content: DiffViewContent, style: EditorTextStyle) -> CGFloat {
        widest(lineWidths(of: content, style: style))
    }

    private static func widest(_ widths: (old: [CGFloat], new: [CGFloat])) -> CGFloat {
        max(widths.old.max() ?? 0, widths.new.max() ?? 0)
    }

    /// 行ごとの本文の幅（ポイント）。横スクロールの範囲と、折り返すかの見積もり（T79）に使う。
    /// ASCII だけの行は等幅のフォントなので、桁数（タブを展開したもの）と空白の幅で求める。ほかの文字（全角の文字など）を
    /// 含む行は空白の幅と同じとは限らないので、描くときと同じフォントと段落の属性で測る
    static func lineWidths(of content: DiffViewContent, style: EditorTextStyle) -> (old: [CGFloat], new: [CGFloat]) {
        let attributes: [NSAttributedString.Key: Any] = [.font: style.font, .paragraphStyle: style.paragraphStyle]
        let spaceWidth = style.spaceWidth
        func widths(_ lines: [String]) -> [CGFloat] {
            lines.map { line in
                line.utf8.allSatisfy { $0 < 0x80 }
                    ? CGFloat(DiffViewContent.columnCount(of: line, tabWidth: style.tabWidth)) * spaceWidth
                    : ceil(NSAttributedString(string: line, attributes: attributes).size().width)
            }
        }
        return (widths(content.oldLines), widths(content.newLines))
    }

    /// 本文のずれの上限。折り返している間は 0（T79）
    var maximumHorizontalOffset: CGFloat {
        guard !wrapsLines else { return 0 }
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
        textFinder.findIndicatorNeedsUpdate = true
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

    // MARK: - 行の組み立て

    /// 行を組み立て、コメントの行を差し込む（T71）
    func makeRows(for diff: FileDiff, layout: DiffLayout) -> DiffRows {
        Self.makeRows(for: diff, layout: layout, context: contextLineCount, focusedChange: focusedChange, expansions: expansions)
            .insertingComments(commentAnchors)
    }

    /// 行を組み立てる。`focusedChange` があれば、その変更だけ（範囲の外ならファイル全体）
    private static func makeRows(
        for diff: FileDiff, layout: DiffLayout, context: Int, focusedChange: Int?, expansions: DiffExpansions
    ) -> DiffRows {
        guard let focusedChange, diff.lines.changes.indices.contains(focusedChange) else {
            return DiffRowBuilder.rows(for: diff, layout: layout, context: context, expansions: expansions)
        }
        return DiffRowBuilder.rows(forChange: focusedChange, in: diff, layout: layout, context: context)
    }

    // MARK: - 展開（DF-04）

    /// 折りたたみを展開する。行の識別子の差から、消えた行を削除し、増えた行を挿入する（表を作り直さない）
    func expand(_ gap: DiffGap, _ direction: DiffExpansionDirection) {
        expansions.expand(gap, direction)
        rowsWillChange()
        apply(makeRows(for: content.diff, layout: layout))
        rowsDidChange()
        requestVisibleDecorations()
    }

    /// 新しい行を差で当てる。識別子が同じで内容の変わった行（折りたたみ、ハンク見出し）は、その行だけ読み直す
    func apply(_ newRows: DiffRows) {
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
        rowsWillChange()
        content = newContent
        expansions = DiffExpansions()
        replaceDecorations()
        let widths = Self.lineWidths(of: newContent, style: renderContext.style)
        widestTextWidth = Self.widest(widths)
        renderContext.update(lineCount: max(newContent.oldLines.count, newContent.newLines.count))
        renderContext.lineWidths = widths
        rows = makeRows(for: newContent.diff, layout: layout)
        rowsDidChange()
        guard isViewLoaded else { return }
        // 行番号の欄の幅が変わると本文の欄の幅も変わる
        updateWrapWidth()
        tableView.reloadData()
        updateHorizontalScroller()
        if let anchor {
            restore(anchor)
        }
        requestVisibleDecorations()
    }

    // MARK: - レイアウトの切り替え（DF-01）

    private func setLayout(_ newLayout: DiffLayout) {
        guard newLayout != renderContext.layout else { return }
        let anchor = isViewLoaded ? visibleAnchor() : nil
        rowsWillChange()
        renderContext.layout = newLayout
        rows = makeRows(for: content.diff, layout: newLayout)
        rowsDidChange()
        guard isViewLoaded else { return }
        // 並列とインラインでは本文の欄の幅が違う（T79）
        updateWrapWidth()
        tableView.reloadData()
        updateHorizontalScroller()
        if let anchor {
            restore(anchor)
        }
        requestVisibleDecorations()
    }

    // MARK: - 文脈行数の変更（T52。SET-04）

    /// 文脈行数が変わった。展開の状態は折りたたみの区間に結び付くので捨て、見ていた行の近くを見せたまま組み立て直す
    private func contextLineCountDidChange() {
        let anchor = isViewLoaded ? visibleAnchor() : nil
        rowsWillChange()
        expansions = DiffExpansions()
        rows = makeRows(for: content.diff, layout: layout)
        rowsDidChange()
        guard isViewLoaded else { return }
        tableView.reloadData()
        updateHorizontalScroller()
        if let anchor {
            restore(anchor)
        }
        requestVisibleDecorations()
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
        case .fileHeader, .collapsed, .hunkHeader, .comment: (nil, nil)
        }
    }

    // MARK: - 折り返し（T79。DF-20）

    /// 表示 > 行を折り返す（エディタと同じ項目とセレクタ）。このビューだけを切り替え、設定の値は変えない
    @objc func toggleLineWrapping(_ sender: Any?) {
        wrapsLinesOverride = !wrapsLines
        setWrapsLines(!wrapsLines)
    }

    /// 折り返しを切り替える。行の高さを測り直し、見ていた行の近くを見せたままにする
    private func setWrapsLines(_ wraps: Bool) {
        guard wraps != wrapsLines else { return }
        let anchor = isViewLoaded ? visibleAnchor() : nil
        wrapsLines = wraps
        guard isViewLoaded else { return }
        updateWrapWidth()
        noteHeightOfAllRows()
        updateHorizontalScroller()
        redrawVisibleRows()
        if let anchor {
            restore(anchor)
        }
        requestVisibleDecorations()
        textFinder.findIndicatorNeedsUpdate = true
    }

    /// 折り返す幅を、今の状態と表の幅から決め直す。変わったら true
    @discardableResult
    func updateWrapWidth() -> Bool {
        renderContext.setWrapWidth(wrapsLines ? renderContext.wrapWidth(inRowWidth: tableView.bounds.width) : nil)
    }

    /// 表の幅が変わった（表が自分の大きさを決めている途中）。その場で行の高さを知らせ直すと表の処理に割り込むので、
    /// 配置をやり直させ、`viewDidLayout` で測り直す
    private func tableWidthDidChangeForWrapping() {
        guard wrapsLines else { return }
        wrapWidthNeedsUpdate = true
        view.needsLayout = true
    }

    /// 折り返していれば、表の幅から折り返す幅を決め直し、変わったら行の高さを測り直す
    private func wrapWidthMayHaveChanged() {
        guard updateWrapWidth() else { return }
        noteHeightOfAllRows()
        redrawVisibleRows()
        textFinder.findIndicatorNeedsUpdate = true
    }

    private func noteHeightOfAllRows() {
        guard !rows.rows.isEmpty else { return }
        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.rows.count))
    }

    /// 行の折り返した行の数（並列は左右の多い方）。本文のない行は 1
    func visualLineCount(ofRow row: Int) -> Int {
        guard rows.rows.indices.contains(row) else { return 1 }
        let diffRow = rows.rows[row]
        let columns: [DiffColumn] = layout == .sideBySide ? [.left, .right] : [.left]
        var count = 1
        for column in columns {
            guard let reference = diffRow.line(in: column, layout: layout) else { continue }
            let text = DiffRowText.text(of: reference, oldLines: content.oldLines, newLines: content.newLines)
            count = max(count, renderContext.visualLines(of: text, reference: reference).count)
        }
        return count
    }

    // MARK: - コマンド

    /// 表示 > 差分をインラインで表示／並べて表示、ツールバーの「差分のレイアウト」
    @objc func toggleDiffLayout(_ sender: Any?) {
        layout = layout == .sideBySide ? .inline : .sideBySide
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleDiffLayout(_:)):
            menuItem.title = DiffPresentation.toggleLayoutTitle(current: layout)
            return true
        case #selector(toggleLineWrapping(_:)):
            menuItem.state = wrapsLines ? .on : .off
            return true
        case #selector(copySelection(_:)):
            return hasCopyableSelection
        case #selector(performTextFinderAction(_:)):
            return Self.textFinderAction(of: menuItem).map(textFinder.validateAction) ?? false
        case #selector(performLineOperationFromMenu(_:)):
            return validateLineOperationItem(menuItem)
        case #selector(addCommentFromMenu(_:)):
            return canBeginComment(rows: contextCommentRows(clickedRow: tableView.clickedRow), column: contextMenuColumn)
        default:
            return false
        }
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
            cell.configure(
                text: hunk.header, font: renderContext.style.font, color: .secondaryLabelColor, accessibilityLabel: label,
                operations: lineOperations, operationsEnabled: lineOperationsEnabled, style: lineOperationStyle
            )
            if !lineOperations.isEmpty {
                cell.operationHandler = { [weak self] operation in
                    self?.performLineOperation(operation, onHunk: hunk)
                }
            }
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
            cell.configure(row: row, left: left, right: right, accessibilityLabel: label, context: renderContext)
            return cell
        case .comment(let id):
            return commentCell(for: id)
        }
    }

    /// コメントの行は内容に合わせた高さ。折り返すときの内容の行は折り返した行の数に合わせた高さ（T79）。ほかは固定の高さ
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.rows.indices.contains(row) else { return tableView.rowHeight }
        if case .comment(let id) = rows.rows[row] {
            return commentHeight(id)
        }
        guard renderContext.wrapWidth != nil else { return tableView.rowHeight }
        return renderContext.rowHeight(lineCount: visualLineCount(ofRow: row))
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

    /// 行を選んだら文字の選択を外す（2 つの選択を同時に持たない。T45）
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !tableView.selectedRowIndexes.isEmpty, renderContext.textSelection != nil {
            setTextSelection(nil)
        }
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

    /// 行の片側（並列）か全体（インライン。`left` だけ）。ハイライトと行内差分の強調は、求め終えていれば付ける
    func sides(of row: DiffRow) -> (DiffLineSide?, DiffLineSide?) {
        func old(_ kind: DiffPresentation.LineKind, _ line: Int, newNumber: Int? = nil) -> DiffLineSide {
            DiffLineSide(
                kind: kind, oldNumber: line, newNumber: newNumber, text: content.oldLines[line],
                highlights: decorations.highlights(.old, line: line),
                changes: kind == .context ? nil : decorations.inlineChanges(.old, line: line),
                reference: DiffLineReference(side: .old, line: line)
            )
        }
        func new(_ kind: DiffPresentation.LineKind, _ line: Int, oldNumber: Int? = nil) -> DiffLineSide {
            DiffLineSide(
                kind: kind, oldNumber: oldNumber, newNumber: line, text: content.newLines[line],
                highlights: decorations.highlights(.new, line: line),
                changes: kind == .context ? nil : decorations.inlineChanges(.new, line: line),
                reference: DiffLineReference(side: .new, line: line)
            )
        }
        let filler = DiffLineSide(kind: .filler, oldNumber: nil, newNumber: nil, text: "")
        switch row {
        case .context(let oldLine, let newLine):
            if layout == .inline {
                return (new(.context, newLine, oldNumber: oldLine), nil)
            }
            return (old(.context, oldLine, newNumber: newLine), new(.context, newLine, oldNumber: oldLine))
        case .removed(let line):
            return (old(.removed, line), nil)
        case .added(let line):
            return (new(.added, line), nil)
        case .pair(let oldLine, let newLine):
            return (oldLine.map { old(.removed, $0) } ?? filler, newLine.map { new(.added, $0) } ?? filler)
        case .fileHeader, .collapsed, .hunkHeader, .comment:
            return (nil, nil)
        }
    }
}
