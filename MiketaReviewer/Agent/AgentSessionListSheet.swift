import AgentKit
import AppKit
import WorkspaceKit

/// セッションの一覧の行の文字列（T69。設計書 2.3 の「セッションの一覧と再開」）。純粋な値
struct AgentSessionListRow: Equatable {
    var title: String
    var date: String
    var origin: String

    init(title: String, date: String, origin: String) {
        self.title = title
        self.date = date
        self.origin = origin
    }

    init(_ item: AgentSessionListItem) {
        title = item.title ?? AgentStrings.untitledSession
        date = item.updatedAt?.formatted(date: .abbreviated, time: .shortened) ?? "—"
        origin = switch item.origin {
        case .app: AgentStrings.sessionOriginApp
        case .external: AgentStrings.sessionOriginExternal
        }
    }

    /// 一覧に出す項目。今のセッションは除く
    static func items(_ items: [AgentSessionListItem], excluding current: AgentSessionReference?) -> [AgentSessionListItem] {
        items.filter { $0.reference != current }
    }
}

/// 「セッションを再開…」のシート（T69。AG-10、WS-05、M11）。
///
/// 標準の表に題名、更新日時、作成元を出す。行を選んで「再開」（Return）か、行のダブルクリックで選ぶ。⎋ で取りやめる
final class AgentSessionListSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    static let tableAccessibilityIdentifier = "agent-session-list"
    static let resumeButtonAccessibilityIdentifier = "agent-session-list-resume"

    private enum Column: String, CaseIterable {
        case title, date, origin

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("agent-session-list-\(rawValue)") }

        var header: String {
            switch self {
            case .title: AgentStrings.sessionTitleColumn
            case .date: AgentStrings.sessionDateColumn
            case .origin: AgentStrings.sessionOriginColumn
            }
        }
    }

    let tableView = NSTableView()
    let resumeButton = NSButton(title: AgentStrings.resume, target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let progress = NSProgressIndicator()
    private let emptyLabel = NSTextField(labelWithString: AgentStrings.noSessionsToResume)
    private let load: @MainActor () async -> [AgentSessionListItem]
    private let current: AgentSessionReference?
    private var loadTask: Task<Void, Never>?
    private(set) var items: [AgentSessionListItem] = []
    private(set) var rows: [AgentSessionListRow] = []
    /// 閉じたときに呼ぶ。選んだ項目、取りやめなら nil
    var onFinish: (@MainActor (AgentSessionListItem?) -> Void)?

    init(current: AgentSessionReference?, load: @escaping @MainActor () async -> [AgentSessionListItem]) {
        self.current = current
        self.load = load
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        loadTask?.cancel()
    }

    override func loadView() {
        let title = NSTextField(labelWithString: AgentStrings.resumeSessionTitle)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.header
            switch column {
            case .title:
                tableColumn.minWidth = 160
                tableColumn.resizingMask = .autoresizingMask
            case .date:
                tableColumn.width = 150
                tableColumn.minWidth = 100
                tableColumn.resizingMask = .userResizingMask
            case .origin:
                tableColumn.width = 110
                tableColumn.minWidth = 80
                tableColumn.resizingMask = .userResizingMask
            }
            tableView.addTableColumn(tableColumn)
        }
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.style = .fullWidth
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked(_:))
        tableView.setAccessibilityLabel(AgentStrings.resumeSessionTitle)
        tableView.setAccessibilityIdentifier(Self.tableAccessibilityIdentifier)
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true
        let overlay = NSStackView(views: [progress, emptyLabel])
        overlay.orientation = .vertical
        overlay.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])

        let cancel = NSButton(title: AgentStrings.cancel, target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        resumeButton.target = self
        resumeButton.action = #selector(resume(_:))
        resumeButton.keyEquivalent = "\r"
        resumeButton.isEnabled = false
        resumeButton.setAccessibilityIdentifier(Self.resumeButtonAccessibilityIdentifier)
        let buttons = NSStackView()
        buttons.addView(cancel, in: .trailing)
        buttons.addView(resumeButton, in: .trailing)

        let stack = NSStackView(views: [title, scrollView, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for view in [scrollView, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        stack.setFrameSize(NSSize(width: 560, height: 360))
        view = stack
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        progress.startAnimation(nil)
        loadTask = Task { [weak self] in
            guard let self else { return }
            let loaded = await self.load()
            guard !Task.isCancelled else { return }
            self.show(loaded)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(tableView)
    }

    /// 読み終わるまで待つ（テスト用）
    func waitForLoad() async {
        await loadTask?.value
    }

    private func show(_ loaded: [AgentSessionListItem]) {
        items = AgentSessionListRow.items(loaded, excluding: current)
        rows = items.map(AgentSessionListRow.init)
        progress.stopAnimation(nil)
        emptyLabel.isHidden = !items.isEmpty
        tableView.reloadData()
        if !items.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        updateResumeButton()
    }

    private func updateResumeButton() {
        resumeButton.isEnabled = items.indices.contains(tableView.selectedRow)
    }

    // MARK: - 表

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Column.allCases.first(where: { $0.identifier == tableColumn.identifier }),
              rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView) ?? makeCell(column)
        let content = rows[row]
        let text = switch column {
        case .title: content.title
        case .date: content.date
        case .origin: content.origin
        }
        cell.textField?.stringValue = text
        cell.textField?.textColor = column == .title && items[row].title != nil ? .labelColor : .secondaryLabelColor
        return cell
    }

    private func makeCell(_ column: Column) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = column.identifier
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        cell.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateResumeButton()
    }

    // MARK: - 操作

    @objc func tableDoubleClicked(_ sender: Any?) {
        guard items.indices.contains(tableView.clickedRow) else { return }
        finish(items[tableView.clickedRow])
    }

    @objc func resume(_ sender: Any?) {
        guard items.indices.contains(tableView.selectedRow) else { return }
        finish(items[tableView.selectedRow])
    }

    @objc func cancel(_ sender: Any?) {
        finish(nil)
    }

    /// 結果を返してからシートを閉じる。`endSheet` は `beginSheet` の終わりの処理（ボタン以外で閉じたときの取りやめ）を
    /// その場で呼ぶので、先に閉じると選んだセッションより先に取りやめが返る
    private func finish(_ result: AgentSessionListItem?) {
        loadTask?.cancel()
        let onFinish = onFinish
        self.onFinish = nil
        onFinish?(result)
        if let sheet = view.window {
            sheet.sheetParent?.endSheet(sheet)
        }
    }

    /// ウィンドウのシートで選ばせる。ウィンドウがなければ取りやめ（nil）
    static func run(
        in window: NSWindow?,
        current: AgentSessionReference?,
        load: @escaping @MainActor () async -> [AgentSessionListItem]
    ) async -> AgentSessionListItem? {
        guard let window else { return nil }
        let controller = AgentSessionListSheet(current: current, load: load)
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled, .resizable]
        sheet.setContentSize(NSSize(width: 560, height: 360))
        sheet.contentMinSize = NSSize(width: 420, height: 260)
        return await withCheckedContinuation { continuation in
            controller.onFinish = { continuation.resume(returning: $0) }
            // ボタン以外で閉じられたら取りやめにする。ボタンで閉じたときは呼び終えている
            window.beginSheet(sheet) { _ in
                controller.onFinish?(nil)
                controller.onFinish = nil
            }
        }
    }
}
