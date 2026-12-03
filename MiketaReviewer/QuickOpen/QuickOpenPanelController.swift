import AppKit
import WorkspaceKit

/// クイックオープンのパネル（設計書 2.3、2.5。仕様 NAV-01）。Xcode の Open Quickly に倣う。
///
/// - ワークスペースのウィンドウの上に浮く小さな `NSPanel`（子ウィンドウ）。上に検索フィールド、下に候補の一覧
///   （view-based の `NSTableView`。アイコン、名前、親のフォルダのパス、一致した文字の太字）
/// - フォーカスは常に検索フィールドに置く。↑↓（と ⌃P、⌃N）で一覧の選択を動かし、Return で開き、Esc で閉じる。
///   日本語 IME の変換中（`hasMarkedText()`）は、これらのキーを IME に任せる（変換の確定・取り消しとして働く）
/// - 候補をクリックしても開く。パネルの外をクリックする（パネルがキーウィンドウでなくなる）と閉じる
/// - 入力のたびに、前の検索をキャンセルしてから、メインアクターの外で検索する（`FileNameIndex.search`）。
///   世代の番号で古い結果を捨てる。索引の作成中は、できている分から候補を出し、作成中の印（小さな回転の印）を出す。
///   索引が変わったら、表示中の検索をやり直す（間引く）
/// - 開くときは固定のタブで開き、エディタへフォーカスを移す（`FileOpenRequest.movesFocusToEditor`）
/// - 入力が空のときは候補を出さない
final class QuickOpenPanelController: NSWindowController, NSWindowDelegate {
    static let panelIdentifier = "quick-open-panel"
    static let searchFieldIdentifier = "quick-open-field"
    static let resultsIdentifier = "quick-open-results"
    static let indexingIndicatorIdentifier = "quick-open-indexing"
    /// 候補の行の識別子の接頭辞。続けて相対パスを付ける（UI テスト）
    static let resultIdentifierPrefix = "quick-open-result:"

    /// パネルの幅
    static let panelWidth: CGFloat = 640
    /// 一度に見せる候補の行の数（これより多ければ一覧をスクロールする）
    static let visibleRowLimit = 10
    /// 索引が変わってから検索をやり直すまでの間
    static let refreshInterval: Duration = .milliseconds(250)

    let session: WorkspaceSession
    let searchField = NSSearchField()
    let tableView = NSTableView()
    /// 表示している候補
    private(set) var results: [FileNameMatch] = []
    /// 検索した語（前後の空白を含む、入力のまま）
    private(set) var query = ""

    private let scrollView = NSScrollView()
    private let separator = NSBox()
    private let messageField = NSTextField(labelWithString: QuickOpenStrings.noMatches)
    private let indexingIndicator = NSProgressIndicator()
    private let iconProvider: FileTreeIconProvider
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var indexObservation: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var listHeightConstraint: NSLayoutConstraint?
    private var isDismissing = false

    /// 検索フィールドの行の高さ
    private static let fieldAreaHeight: CGFloat = 52

    init(session: WorkspaceSession, iconProvider: FileTreeIconProvider = FileTreeIconProvider()) {
        self.session = session
        self.iconProvider = iconProvider
        let panel = QuickOpenPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.fieldAreaHeight),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        super.init(window: panel)
        configure(panel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        searchTask?.cancel()
        indexObservation?.cancel()
        refreshTask?.cancel()
    }

    // MARK: - 組み立て

    private func configure(_ panel: QuickOpenPanel) {
        panel.title = QuickOpenStrings.panelTitle
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isFloatingPanel = false
        panel.animationBehavior = .utilityWindow
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.setAccessibilityIdentifier(Self.panelIdentifier)
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss(restoringFocus: true) }

        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active

        searchField.placeholderString = QuickOpenStrings.placeholder
        searchField.controlSize = .large
        searchField.font = .systemFont(ofSize: 17)
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.target = self
        searchField.action = #selector(searchFieldDidChange(_:))
        searchField.delegate = self
        searchField.setAccessibilityLabel(QuickOpenStrings.panelTitle)
        searchField.setAccessibilityIdentifier(Self.searchFieldIdentifier)
        searchField.translatesAutoresizingMaskIntoConstraints = false

        indexingIndicator.style = .spinning
        indexingIndicator.controlSize = .small
        indexingIndicator.isDisplayedWhenStopped = false
        indexingIndicator.toolTip = QuickOpenStrings.indexing
        indexingIndicator.setAccessibilityLabel(QuickOpenStrings.indexing)
        indexingIndicator.setAccessibilityIdentifier(Self.indexingIndicatorIdentifier)
        indexingIndicator.translatesAutoresizingMaskIntoConstraints = false

        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.rowHeight = QuickOpenResultCellView.rowHeight
        tableView.backgroundColor = .clear
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        // フォーカスは検索フィールドに置いたまま、一覧の選択だけを動かす
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(tableViewClicked(_:))
        tableView.setAccessibilityLabel(QuickOpenStrings.resultsLabel)
        tableView.setAccessibilityIdentifier(Self.resultsIdentifier)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        messageField.textColor = .secondaryLabelColor
        messageField.alignment = .center
        messageField.translatesAutoresizingMaskIntoConstraints = false

        for view in [searchField, indexingIndicator, separator, scrollView, messageField] as [NSView] {
            background.addSubview(view)
        }
        let listHeight = scrollView.heightAnchor.constraint(equalToConstant: 0)
        listHeightConstraint = listHeight
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: background.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: indexingIndicator.leadingAnchor, constant: -8),
            indexingIndicator.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            indexingIndicator.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
            separator.topAnchor.constraint(equalTo: background.topAnchor, constant: Self.fieldAreaHeight),
            separator.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            listHeight,
            messageField.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            messageField.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            messageField.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
        ])
        panel.contentView = background
        updateLayout()
    }

    // MARK: - 出す・閉じる

    /// パネルを出しているか
    var isShown: Bool { window?.isVisible ?? false }

    /// `parent`（ワークスペースのウィンドウ）の上にパネルを出し、検索フィールドにフォーカスを置く。
    /// 出していれば、入力を全選択し直す（前回の入力は残す。Xcode と同じ）
    func show(over parent: NSWindow) {
        guard let panel = window else { return }
        if !panel.isVisible {
            isDismissing = false
            if panel.parent !== parent {
                panel.parent?.removeChildWindow(panel)
                parent.addChildWindow(panel, ordered: .above)
            }
            startObservingIndex()
            updateQuery(searchField.stringValue, force: true)
            position(over: parent)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
    }

    /// パネルを閉じる。`restoringFocus` なら、親のウィンドウをキーウィンドウに戻す（Esc、開いたとき）
    func dismiss(restoringFocus: Bool) {
        guard let panel = window, !isDismissing else { return }
        isDismissing = true
        defer { isDismissing = false }
        searchTask?.cancel()
        searchTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        indexObservation?.cancel()
        indexObservation = nil
        let parent = panel.parent
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if restoringFocus {
            parent?.makeKeyAndOrderFront(nil)
        }
    }

    /// 親のウィンドウの内容の上端の近くに、左右の中央にそろえて置く
    private func position(over parent: NSWindow) {
        guard let panel = window else { return }
        let content = parent.convertToScreen(parent.contentLayoutRect)
        let width = min(Self.panelWidth, max(320, parent.frame.width - 40))
        let height = panel.frame.height
        let top = content.maxY - 40
        panel.setFrame(NSRect(x: (parent.frame.midX - width / 2).rounded(), y: top - height, width: width, height: height), display: false)
    }

    // MARK: - 検索

    @objc private func searchFieldDidChange(_ sender: Any?) {
        textDidChange()
    }

    private func textDidChange() {
        // 変換中の文字は確定してから探す
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
        updateQuery(searchField.stringValue)
    }

    /// 検索の語を変えて探し直す。前の検索はキャンセルし、古い結果は表示しない
    func updateQuery(_ text: String, force: Bool = false) {
        guard force || text != query else { return }
        query = text
        searchTask?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searchTask = nil
            apply([])
            return
        }
        let index = session.fileIndex
        searchTask = Task { [weak self] in
            let matches: [FileNameMatch]
            do {
                matches = try await index.search(text)
            } catch {
                return   // キャンセル
            }
            guard let self, self.searchGeneration == generation else { return }
            self.searchTask = nil
            self.apply(matches)
        }
    }

    /// 進んでいる検索が終わるまで待つ（テスト用）
    func waitForPendingSearch() async {
        while let task = searchTask {
            await task.value
            if searchTask == task { searchTask = nil }
        }
    }

    /// 結果を一覧に写す。選んでいたファイルがまだあれば選んだままにし、なければ先頭を選ぶ
    private func apply(_ matches: [FileNameMatch]) {
        let previous = selectedResult?.path
        results = matches
        tableView.reloadData()
        let row = previous.flatMap { path in matches.firstIndex { $0.path == path } } ?? (matches.isEmpty ? nil : 0)
        if let row {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        } else {
            tableView.deselectAll(nil)
        }
        updateLayout()
        if matches.isEmpty, hasQuery {
            announce(QuickOpenStrings.noMatches)
        }
    }

    private var hasQuery: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 一覧の高さとパネルの高さを、候補の数に合わせる（上端は動かさない）
    private func updateLayout() {
        let rows = min(results.count, Self.visibleRowLimit)
        let listHeight: CGFloat
        if !hasQuery {
            listHeight = 0
        } else if rows == 0 {
            listHeight = QuickOpenResultCellView.rowHeight
        } else {
            // .inset の一覧は上下に余白を持つ
            listHeight = CGFloat(rows) * (QuickOpenResultCellView.rowHeight + tableView.intercellSpacing.height) + 10
        }
        listHeightConstraint?.constant = listHeight
        separator.isHidden = !hasQuery
        scrollView.isHidden = rows == 0
        messageField.isHidden = !hasQuery || rows > 0
        guard let panel = window else { return }
        let height = Self.fieldAreaHeight + (hasQuery ? listHeight + 1 : 0)
        var frame = panel.frame
        if frame.height != height {
            frame.origin.y += frame.height - height
            frame.size.height = height
            panel.setFrame(frame, display: panel.isVisible)
        }
    }

    // MARK: - 索引の購読

    /// 索引の作成中の印と、索引が変わったときの検索のやり直し。パネルを出している間だけ購読する
    private func startObservingIndex() {
        indexObservation?.cancel()
        let index = session.fileIndex
        updateIndexingIndicator(index.state)
        var lastRevision = index.revision
        indexObservation = Task { [weak self] in
            for await (state, revision) in Observations({ (index.state, index.revision) }) {
                guard let self else { return }
                self.updateIndexingIndicator(state)
                if revision != lastRevision {
                    lastRevision = revision
                    self.scheduleRefresh()
                }
            }
        }
    }

    private func updateIndexingIndicator(_ state: FileNameIndex.State) {
        if state == .building {
            indexingIndicator.startAnimation(nil)
        } else {
            indexingIndicator.stopAnimation(nil)
        }
    }

    /// 索引が変わった。表示中の検索を、少し待ってからやり直す（作成中に塊ごとに探し直さない）
    private func scheduleRefresh() {
        guard refreshTask == nil, hasQuery else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: Self.refreshInterval)
            guard let self, !Task.isCancelled else { return }
            self.refreshTask = nil
            self.updateQuery(self.query, force: true)
        }
    }

    // MARK: - 選択と開く

    /// 選んでいる候補
    var selectedResult: FileNameMatch? {
        let row = tableView.selectedRow
        return results.indices.contains(row) ? results[row] : nil
    }

    /// 選択を `offset` 行動かす（端で止まる）
    func moveSelection(by offset: Int) {
        guard !results.isEmpty else { return }
        let current = tableView.selectedRow
        let row = current < 0 ? (offset > 0 ? 0 : results.count - 1) : min(max(current + offset, 0), results.count - 1)
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
        announceSelection()
    }

    /// 選んでいる候補を、固定のタブで開いてパネルを閉じる。エディタへフォーカスを移す
    func openSelectedResult() {
        guard let match = selectedResult else { return }
        session.requestOpen(FileOpenRequest(path: match.path, presentation: .pinned, movesFocusToEditor: true))
        dismiss(restoringFocus: true)
    }

    @objc private func tableViewClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        guard results.indices.contains(row) else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        openSelectedResult()
    }

    // MARK: - VoiceOver（NFR-09）

    /// フォーカスは検索フィールドにあるので、選択が動いたら候補を読み上げさせる
    private func announceSelection() {
        NSAccessibility.post(element: tableView, notification: .selectedRowsChanged)
        guard let match = selectedResult else { return }
        announce(QuickOpenStrings.resultLabel(name: match.name, directory: match.directory))
    }

    private func announce(_ text: String) {
        guard isShown else { return }
        NSAccessibility.post(element: searchField, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    // MARK: - NSWindowDelegate

    /// パネルの外をクリックした（ほかのウィンドウがキーになった）ら閉じる
    func windowDidResignKey(_ notification: Notification) {
        dismiss(restoringFocus: false)
    }
}

// MARK: - 検索フィールド

extension QuickOpenPanelController: NSSearchFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        textDidChange()
    }

    /// 検索フィールドのキー。変換中（marked text がある間）は IME に任せ、確定・取り消しとして働かせる
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
            moveSelection(by: -Self.visibleRowLimit)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
            moveSelection(by: Self.visibleRowLimit)
        case #selector(NSResponder.insertNewline(_:)):
            openSelectedResult()
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss(restoringFocus: true)
        default:
            return false
        }
        return true
    }
}

// MARK: - 候補の一覧

extension QuickOpenPanelController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        results.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: QuickOpenResultCellView.identifier, owner: self) as? QuickOpenResultCellView
            ?? QuickOpenResultCellView()
        let match = results[row]
        cell.configure(with: match, icon: iconProvider.icon(forFileNamed: match.name))
        // 行のビューに付けた識別子はアクセシビリティに出ないので、セルに付ける（設計書 2.5）
        cell.setAccessibilityIdentifier(Self.resultIdentifierPrefix + match.path.description)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        QuickOpenRowView()
    }
}

/// クイックオープンのパネル。タイトルバーを隠しても、キーウィンドウになって入力を受ける
final class QuickOpenPanel: NSPanel {
    /// Esc（検索フィールドの外にフォーカスがあるとき）
    var onCancel: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
