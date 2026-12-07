import AppKit
import WorkspaceKit

// コメントの下書きの一覧（T71。設計書 2.3 の「コメントの下書き」、2.5 の「レビューコメント」。仕様 RV-02。計画 3 の M13）

/// 下書きの一覧の文言
enum ReviewDraftsPresentation {
    /// 入力欄の上のボタン「コメントの下書き（n 件）」
    static func buttonTitle(count: Int) -> String {
        String(localized: "Comment Drafts (\(count))", comment: "Button above the agent message field that lists review comment drafts. The argument is the number of drafts")
    }

    static let listLabel = String(localized: "Comment Drafts", comment: "Accessibility label of the list of review comment drafts")
    static let openTitle = String(localized: "Open", comment: "Button that opens the diff of the selected review comment draft")
    static let sendTitle = String(localized: "Send All", comment: "Button that sends all review comment drafts to the agent")
    static let targetLabel = String(localized: "Send To", comment: "Accessibility label of the pop-up button that chooses the session that receives the review comments")
    static let currentSessionTitle = String(localized: "Current Session", comment: "Item of the pop-up button that sends review comments to the current agent session")
    static let newSessionTitle = String(localized: "New Session", comment: "Item of the pop-up button that sends review comments to a new agent session")
    static let cannotSendToolTip = String(
        localized: "You can send comments when the agent isn’t working.",
        comment: "Tooltip of the disabled Send All button for review comments while the agent can't receive a message"
    )

    /// 送信のプロンプトの文言（アプリの言語）
    static var promptLabels: ReviewPrompt.Labels {
        ReviewPrompt.Labels(
            introduction: String(
                localized: "Please address the following review comments.",
                comment: "First sentence of the prompt that sends review comments to the agent"
            ),
            oldSide: String(
                localized: "(old version)",
                comment: "Added after the file and lines of a review comment on the old side of a diff in the prompt sent to the agent"
            )
        )
    }

    /// 一覧の 1 行目（「a.swift — 新しい側 12〜14 行目」）
    static func place(of comment: ReviewComment, name: String? = nil) -> String {
        let lines = DiffCommentPresentation.lineDescription(side: comment.side, lines: comment.lines)
        return String(
            localized: "\(name ?? comment.source.location.name) — \(lines)",
            comment: "First line of a review comment draft in the list. The arguments are the file name and the side and lines"
        )
    }

    /// 一覧の 2 行目（本文の 1 行目）
    static func summary(of comment: ReviewComment) -> String {
        comment.body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }
}

/// コメントの送信先（M14）
enum ReviewSendTarget: CaseIterable {
    case currentSession
    case newSession
}

/// 下書きの一覧（ポップオーバーの中身）。行は作った順。「開く」（ダブルクリックも）でそのコメントの差分を開き、「削除…」は確かめてから消す。
/// 送信先を選んで「すべて送信」でまとめて送る（T72）
final class ReviewDraftsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    static let listAccessibilityIdentifier = "agent-review-drafts-list"
    static let openAccessibilityIdentifier = "agent-review-drafts-open"
    static let deleteAccessibilityIdentifier = "agent-review-drafts-delete"
    static let sendAccessibilityIdentifier = "agent-review-drafts-send"
    static let targetAccessibilityIdentifier = "agent-review-drafts-target"

    let reviewComments: ReviewComments
    /// 「開く」
    var onOpen: (@MainActor (ReviewCommentID) -> Void)?
    /// 「削除…」。確かめてから消す（パネルが確かめる）
    var onDelete: (@MainActor (ReviewCommentID) -> Void)?
    /// 「すべて送信」
    var onSend: (@MainActor (ReviewSendTarget) -> Void)?
    var hasCurrentSession = true {
        didSet { if hasCurrentSession != oldValue { updateButtons() } }
    }

    /// 送信先ごとに送れるか（パネルが状態から決める）
    var sendableTargets: Set<ReviewSendTarget> = [] {
        didSet {
            guard sendableTargets != oldValue else { return }
            updateButtons()
        }
    }

    let tableView = NSTableView()
    let openButton = NSButton(title: ReviewDraftsPresentation.openTitle, target: nil, action: nil)
    let deleteButton = NSButton(title: DiffCommentPresentation.deleteTitle, target: nil, action: nil)
    let sendButton = NSButton(title: ReviewDraftsPresentation.sendTitle, target: nil, action: nil)
    let targetPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) var drafts: [ReviewComment] = []
    private var fileNames: [String: String] = [:]
    private var observation: Task<Void, Never>?

    private let workspacePrefix: [String]

    init(reviewComments: ReviewComments, workspacePrefix: [String] = []) {
        self.workspacePrefix = workspacePrefix
        self.reviewComments = reviewComments
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observation?.cancel()
    }

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("draft"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.rowHeight = 38
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openSelected(_:))
        tableView.setAccessibilityLabel(ReviewDraftsPresentation.listLabel)
        tableView.setAccessibilityIdentifier(Self.listAccessibilityIdentifier)

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        for (button, identifier, action) in [
            (openButton, Self.openAccessibilityIdentifier, #selector(openSelected(_:))),
            (deleteButton, Self.deleteAccessibilityIdentifier, #selector(deleteSelected(_:))),
        ] {
            button.bezelStyle = .push
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(identifier)
        }
        openButton.keyEquivalent = "\r"
        sendButton.bezelStyle = .push
        sendButton.controlSize = .small
        sendButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sendButton.target = self
        sendButton.action = #selector(sendAll(_:))
        sendButton.setAccessibilityIdentifier(Self.sendAccessibilityIdentifier)
        targetPopUp.addItems(withTitles: [ReviewDraftsPresentation.currentSessionTitle, ReviewDraftsPresentation.newSessionTitle])
        targetPopUp.autoenablesItems = false
        targetPopUp.controlSize = .small
        targetPopUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        targetPopUp.target = self
        targetPopUp.action = #selector(targetChanged(_:))
        targetPopUp.setAccessibilityLabel(ReviewDraftsPresentation.targetLabel)
        targetPopUp.setAccessibilityIdentifier(Self.targetAccessibilityIdentifier)
        targetPopUp.toolTip = ReviewDraftsPresentation.targetLabel
        let buttons = NSStackView(views: [deleteButton, openButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let sending = NSStackView(views: [targetPopUp, sendButton])
        sending.orientation = .horizontal
        sending.spacing = 6
        let separator = NSBox()
        separator.boxType = .separator

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 280))
        for subview in [scrollView, buttons, separator, sending] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            buttons.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 8),
            buttons.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            separator.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            sending.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            sending.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            sending.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 12),
            sending.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
            view.widthAnchor.constraint(equalToConstant: 380),
            view.heightAnchor.constraint(equalToConstant: 280),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        reload()
        let reviewComments = reviewComments
        observation = Task { [weak self] in
            for await _ in Observations({ reviewComments.drafts }) {
                guard let self else { return }
                self.reload()
            }
        }
    }

    /// 下書きを読み直す。選んでいたコメントがあれば選んだままにし、なければ先頭を選ぶ
    func reload() {
        let selectedID = selectedComment?.id
        drafts = reviewComments.drafts
        fileNames = FileDisplayNames.names(for: drafts.map { path(of: $0) })
        guard isViewLoaded else { return }
        tableView.reloadData()
        let index = selectedID.flatMap { id in drafts.firstIndex { $0.id == id } } ?? (drafts.isEmpty ? nil : 0)
        if let index {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        updateButtons()
    }

    var selectedComment: ReviewComment? {
        let row = tableView.selectedRow
        return drafts.indices.contains(row) ? drafts[row] : nil
    }

    private func updateButtons() {
        guard isViewLoaded else { return }
        openButton.isEnabled = selectedComment != nil
        deleteButton.isEnabled = selectedComment != nil
        for (index, target) in ReviewSendTarget.allCases.enumerated() {
            targetPopUp.item(at: index)?.isEnabled = sendableTargets.contains(target)
        }
        // 選んでいる送信先に送れなければ、送れるほうへ切り替える（新しいセッションを始められないときなど）
        if !hasCurrentSession {
            targetPopUp.selectItem(at: 1)
        } else if !sendableTargets.contains(selectedTarget), let other = ReviewSendTarget.allCases.first(where: sendableTargets.contains) {
            targetPopUp.selectItem(at: ReviewSendTarget.allCases.firstIndex(of: other) ?? 0)
        }
        let canSend = !drafts.isEmpty && sendableTargets.contains(selectedTarget)
        sendButton.isEnabled = canSend
        sendButton.toolTip = canSend || drafts.isEmpty ? nil : ReviewDraftsPresentation.cannotSendToolTip
    }

    /// 選んでいる送信先（既定は今のセッション）
    var selectedTarget: ReviewSendTarget {
        let index = targetPopUp.indexOfSelectedItem
        return ReviewSendTarget.allCases.indices.contains(index) ? ReviewSendTarget.allCases[index] : .currentSession
    }

    @objc func targetChanged(_ sender: Any?) {
        updateButtons()
    }

    @objc func sendAll(_ sender: Any?) {
        guard !drafts.isEmpty, sendableTargets.contains(selectedTarget) else {
            NSSound.beep()
            return
        }
        onSend?(selectedTarget)
    }

    @objc func openSelected(_ sender: Any?) {
        guard let comment = selectedComment else { return }
        onOpen?(comment.id)
    }

    @objc func deleteSelected(_ sender: Any?) {
        guard let comment = selectedComment else { return }
        onDelete?(comment.id)
    }

    // MARK: - 表

    private func path(of comment: ReviewComment) -> String {
        ReviewPrompt.path(of: comment.source.location, workspacePrefix: workspacePrefix)
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        drafts.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("ReviewDraftCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? ReviewDraftCellView ?? ReviewDraftCellView()
        cell.identifier = identifier
        let comment = drafts[row]
        cell.configure(comment, name: fileNames[path(of: comment)])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
    }
}

/// 下書きの一覧の行（場所と本文の 1 行目）
final class ReviewDraftCellView: NSTableCellView {
    let placeLabel = NSTextField(labelWithString: "")
    let summaryLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        placeLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        placeLabel.lineBreakMode = .byTruncatingMiddle
        summaryLabel.font = .preferredFont(forTextStyle: .subheadline)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [placeLabel, summaryLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        textField = placeLabel
        for label in [placeLabel, summaryLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(_ comment: ReviewComment, name: String?) {
        placeLabel.stringValue = ReviewDraftsPresentation.place(of: comment, name: name)
        summaryLabel.stringValue = ReviewDraftsPresentation.summary(of: comment)
        toolTip = comment.body
        setAccessibilityLabel("\(placeLabel.stringValue), \(summaryLabel.stringValue)")
    }
}
