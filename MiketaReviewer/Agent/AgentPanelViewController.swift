import AgentKit
import AppKit
import SyntaxKit
import WorkspaceKit

/// インスペクタのエージェントの対話パネル（仕様 4.6、設計書 2.3。AG-01、AG-02、WS-07）。
///
/// 上から、知らせ（制限モード、CLI の検出の結果、開始中など）、Git リポジトリでないことの知らせ、会話（view-based の
/// `NSTableView`。1 行が 1 項目）、入力欄の順に並べる。会話は `AgentArea.conversation` を購読し、変わった行だけを
/// 作り直す（ストリーミング中は最後の行だけ）。行の高さは本文を測って決め、作り直した行だけ
/// `noteHeightOfRows(withIndexesChanged:)` で知らせる。コードブロックは作り直した後に `SyntaxKit` で塗る
final class AgentPanelViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    /// UI テストでパネルを探すための識別子（NFR-09）
    static let accessibilityIdentifier = "agent-panel"
    static let conversationAccessibilityIdentifier = "agent-conversation"
    static let sendButtonAccessibilityIdentifier = "agent-send-button"
    static let stopButtonAccessibilityIdentifier = "agent-stop-button"
    static let modePopupAccessibilityIdentifier = "agent-mode-popup"
    static let modelPopupAccessibilityIdentifier = "agent-model-popup"
    static let effortPopupAccessibilityIdentifier = "agent-effort-popup"
    static let denyReasonFieldAccessibilityIdentifier = "agent-deny-reason-field"
    static let newSessionButtonAccessibilityIdentifier = "agent-new-session-button"
    static let resumeSessionButtonAccessibilityIdentifier = "agent-resume-session-button"
    static let bannerAccessibilityIdentifier = "agent-banner"
    /// コードブロックを塗るまでの待ち（ストリーミング中に塗り直しを重ねない）
    static let highlightDelay: Duration = .milliseconds(150)

    let model: AgentPanelModel
    private let highlighter: any SyntaxHighlighting
    /// ファイルの参照をリンクにする（T65）。nil ならリンクにしない
    private let links: ChatFileLinks?
    /// ファイルの参照のリンクが押されたとき（T65）。ウィンドウがエディタでその行を開く
    var onOpenLocation: (@MainActor (FileLocation) -> Void)?
    /// 権限要求の行の「差分を表示」が押されたとき（T68）。ウィンドウが提案のタブを開く
    var onShowProposal: (@MainActor (EditProposal) -> Void)?
    /// ターンの要約のファイルのリンクと「このセッション全体の変更を表示」（T70）。ウィンドウがターンの差分のタブを開く
    var onShowTurnChange: (@MainActor (TurnChangeTarget) -> Void)?
    /// コメントの下書きの一覧の「開く」（T71）。ウィンドウがそのコメントの差分を開く
    var onOpenReviewComment: (@MainActor (ReviewCommentID) -> Void)?
    /// コメントの下書き（T71）。nil なら下書きのボタンを出さない
    let reviewComments: ReviewComments?
    /// 下書きを消す確認（T71）。テストは差し替える
    var reviewCommentPrompter: any ReviewCommentPrompting = ReviewCommentAlert()
    static let reviewDraftsButtonAccessibilityIdentifier = "agent-review-drafts"
    /// 入力欄の上の「コメントの下書き（n 件）」。下書きがあるときだけ出す
    let reviewDraftsButton = NSButton(title: "", target: nil, action: nil)
    /// 下書きの一覧のポップオーバー（開いている間だけ）
    var reviewDraftsPopover: NSPopover?
    /// 開いている一覧（T72。送れる送信先を直す）
    var reviewDraftsList: ReviewDraftsViewController?
    /// 動いているコメントの送信（テストで終わりを待つ。T72）
    var reviewSendTask: Task<Void, Never>?
    /// 下書きから送信のプロンプトを作る（T72）。ウィンドウがワークスペースの位置を渡して差し替える
    var reviewPromptBuilder: @MainActor ([ReviewComment]) -> String = {
        ReviewPrompt.text(for: $0, workspacePrefix: [], labels: ReviewDraftsPresentation.promptLabels)
    }
    var reviewDraftsObservation: Task<Void, Never>?
    /// 下書きのボタンがあるときの入力欄の上端と、ないときの上端
    var inputTopWithDrafts: NSLayoutConstraint?
    var inputTopWithoutDrafts: NSLayoutConstraint?
    /// 「編集して承認…」で、提案の直せる文字列（Write は全文、Edit は置換の後の文字列）を直させる。nil は取りやめ。
    /// テストは差し替える
    var asksRevisedText: @MainActor (EditProposal) async -> String? = { _ in nil }
    /// 開いている折りたたみの行（項目の ID）。既定は畳む（T65）
    private(set) var expandedItems: Set<Int> = []

    /// 表示している行
    private struct Row {
        var id: Int
        var content: ConversationItem.Content
        var presentation: ChatRowContent
        /// 測った高さ（幅ごと）
        var height: (width: CGFloat, value: CGFloat)?
    }

    private var rows: [Row] = []
    /// 最後の更新で作り直した行（テスト用。ストリーミングで最後の行だけを作り直すことを確かめる）
    private(set) var lastRebuiltRows: IndexSet = []
    private var conversationObservation: Task<Void, Never>?
    private var proposalObservation: Task<Void, Never>?
    private var stateObservation: Task<Void, Never>?
    private var highlightTasks: [Int: Task<Void, Never>] = [:]
    /// 最後に高さを測った幅
    private var measuredWidth: CGFloat = 0

    // MARK: - ビュー

    let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let bannerBox = NSStackView()
    private let bannerIcon = NSImageView()
    private let bannerProgress = NSProgressIndicator()
    private let bannerTitle = NSTextField(wrappingLabelWithString: "")
    private let bannerMessage = NSTextField(wrappingLabelWithString: "")
    let bannerButton = NSButton(title: "", target: nil, action: nil)
    private let notRepositoryLabel = NSTextField(wrappingLabelWithString: AgentStrings.notRepository)
    private let emptyState = NSStackView()
    let newSessionButton = NSButton(title: AgentStrings.newSession, target: nil, action: nil)
    /// 会話がないときの「セッションを再開…」（T69）。受け手はウィンドウのコントローラ（`resumeAgentSession(_:)`）
    let resumeSessionButton = NSButton(title: AgentStrings.resumeSession, target: nil, action: #selector(WorkspaceWindowController.resumeAgentSession(_:)))
    let inputView = ChatInputTextView()
    private let inputScrollView = NSScrollView()
    let sendButton = NSButton(title: AgentStrings.send, target: nil, action: nil)
    /// ターンの最中に送信のボタンと入れ替えて出す（AG-03。T66）
    let stopButton = NSButton(title: AgentStrings.stop, target: nil, action: nil)
    /// メンションの補完と解決（T66）。nil なら本文を文字のまま送る
    let mentions: ChatMentionSource?
    /// 権限モード、モデル、推論の強さの選択（T67。AG-08、AG-09）
    let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let modelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let effortPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let controlsStack = NSStackView()
    private var controlsObservation: Task<Void, Never>?
    /// 権限確認を省略するモードへの切り替えを確かめる（警告。M9）。引数はモードの名前、答えは切り替えるか。
    /// テストは差し替える
    var confirmsSkippingPermissions: @MainActor (String) async -> Bool = { _ in false }
    /// 拒否の理由を尋ねる。nil は取りやめ。テストは差し替える
    var asksDenyReason: @MainActor () async -> String? = { nil }
    private var bannerAction: AgentPanelState.Action?

    init(
        model: AgentPanelModel,
        highlighter: any SyntaxHighlighting = SyntaxHighlighter(),
        links: ChatFileLinks? = nil,
        mentions: ChatMentionSource? = nil,
        reviewComments: ReviewComments? = nil,
        sendKey: @escaping @MainActor () -> AgentSendKey = { .return }
    ) {
        self.model = model
        self.highlighter = highlighter
        self.links = links
        self.mentions = mentions
        self.reviewComments = reviewComments
        inputView.sendKey = sendKey
        super.init(nibName: nil, bundle: nil)
        confirmsSkippingPermissions = { [weak self] mode in
            await Self.confirmSkippingPermissions(mode: mode, in: self?.view.window)
        }
        asksDenyReason = { [weak self] in
            await Self.askDenyReason(in: self?.view.window)
        }
        asksRevisedText = { [weak self] proposal in
            await RevisedEditSheet.run(for: proposal, in: self?.view.window)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        conversationObservation?.cancel()
        proposalObservation?.cancel()
        stateObservation?.cancel()
        controlsObservation?.cancel()
        reviewDraftsObservation?.cancel()
        highlightTasks.values.forEach { $0.cancel() }
    }

    override func loadView() {
        let view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityLabel(AgentStrings.panelTitle)
        view.setAccessibilityIdentifier(Self.accessibilityIdentifier)

        configureBanner()
        notRepositoryLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        notRepositoryLabel.textColor = .secondaryLabelColor
        notRepositoryLabel.isHidden = true
        configureTable()
        configureEmptyState()
        let inputArea = makeInputArea()

        let header = NSStackView(views: [bannerBox, notRepositoryLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 4, right: 12)
        header.setHuggingPriority(.defaultHigh, for: .vertical)
        header.detachesHiddenViews = true

        for subview in [header, scrollView, emptyState, inputArea] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: guide.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bannerBox.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            notRepositoryLabel.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: inputArea.topAnchor),
            emptyState.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyState.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            emptyState.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),
            inputArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            inputArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            inputArea.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
        ])
        self.view = view
    }

    private func configureBanner() {
        bannerIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        bannerIcon.contentTintColor = .systemYellow
        bannerIcon.setContentHuggingPriority(.required, for: .horizontal)
        bannerProgress.style = .spinning
        bannerProgress.controlSize = .small
        bannerProgress.isDisplayedWhenStopped = false
        bannerTitle.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        bannerMessage.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        bannerMessage.textColor = .secondaryLabelColor
        bannerButton.bezelStyle = .push
        bannerButton.controlSize = .small
        bannerButton.target = self
        bannerButton.action = #selector(performBannerAction(_:))

        let texts = NSStackView(views: [bannerTitle, bannerMessage, bannerButton])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 4
        texts.detachesHiddenViews = true
        bannerBox.setViews([bannerIcon, bannerProgress, texts], in: .leading)
        bannerBox.orientation = .horizontal
        bannerBox.alignment = .top
        bannerBox.spacing = 8
        bannerBox.detachesHiddenViews = true
        bannerBox.setAccessibilityElement(true)
        bannerBox.setAccessibilityRole(.group)
        bannerBox.setAccessibilityIdentifier(Self.bannerAccessibilityIdentifier)
        bannerBox.isHidden = true
    }

    private func configureTable() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("conversation"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.selectionHighlightStyle = .none
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(AgentStrings.conversation)
        tableView.setAccessibilityIdentifier(Self.conversationAccessibilityIdentifier)
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipViewFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification, object: scrollView.contentView
        )
    }

    private func configureEmptyState() {
        let label = NSTextField(wrappingLabelWithString: AgentStrings.emptyConversation)
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        newSessionButton.bezelStyle = .push
        newSessionButton.target = self
        newSessionButton.action = #selector(startNewSession(_:))
        newSessionButton.setAccessibilityIdentifier(Self.newSessionButtonAccessibilityIdentifier)
        resumeSessionButton.bezelStyle = .push
        resumeSessionButton.setAccessibilityIdentifier(Self.resumeSessionButtonAccessibilityIdentifier)
        emptyState.setViews([label, newSessionButton, resumeSessionButton], in: .center)
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 10
    }

    private func makeInputArea() -> NSView {
        let separator = NSBox()
        separator.boxType = .separator
        inputView.placeholder = AgentStrings.messagePlaceholder
        inputView.delegate = self
        inputView.onSubmit = { [weak self] in self?.submit() }
        inputView.mentions = mentions
        inputScrollView.documentView = inputView
        inputScrollView.hasVerticalScroller = true
        inputScrollView.autohidesScrollers = true
        inputScrollView.drawsBackground = false
        inputScrollView.borderType = .noBorder
        sendButton.bezelStyle = .push
        sendButton.target = self
        sendButton.action = #selector(sendMessage(_:))
        sendButton.setAccessibilityIdentifier(Self.sendButtonAccessibilityIdentifier)
        stopButton.bezelStyle = .push
        stopButton.target = self
        stopButton.action = #selector(stopTurn(_:))
        stopButton.isHidden = true
        stopButton.setAccessibilityIdentifier(Self.stopButtonAccessibilityIdentifier)
        configureControls()
        reviewDraftsButton.bezelStyle = .accessoryBarAction
        reviewDraftsButton.controlSize = .small
        reviewDraftsButton.font = .preferredFont(forTextStyle: .subheadline)
        reviewDraftsButton.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: nil)
        reviewDraftsButton.imagePosition = .imageLeading
        reviewDraftsButton.target = self
        reviewDraftsButton.action = #selector(showReviewDrafts(_:))
        reviewDraftsButton.setAccessibilityIdentifier(Self.reviewDraftsButtonAccessibilityIdentifier)
        reviewDraftsButton.isHidden = true

        let area = NSView()
        for subview in [separator, reviewDraftsButton, inputScrollView, controlsStack, sendButton, stopButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            area.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: area.topAnchor),
            separator.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            reviewDraftsButton.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4),
            reviewDraftsButton.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 8),
            reviewDraftsButton.trailingAnchor.constraint(lessThanOrEqualTo: area.trailingAnchor, constant: -8),
            inputScrollView.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 8),
            inputScrollView.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -8),
            inputScrollView.heightAnchor.constraint(equalToConstant: 64),
            sendButton.topAnchor.constraint(equalTo: inputScrollView.bottomAnchor, constant: 4),
            sendButton.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -12),
            sendButton.bottomAnchor.constraint(equalTo: area.bottomAnchor, constant: -10),
            stopButton.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
            stopButton.trailingAnchor.constraint(equalTo: sendButton.trailingAnchor),
            // 選択は送るボタンの左に並べる。狭ければ名前を切る
            controlsStack.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
            controlsStack.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 10),
            controlsStack.trailingAnchor.constraint(lessThanOrEqualTo: sendButton.leadingAnchor, constant: -8),
            controlsStack.trailingAnchor.constraint(lessThanOrEqualTo: stopButton.leadingAnchor, constant: -8),
        ])
        inputTopWithDrafts = inputScrollView.topAnchor.constraint(equalTo: reviewDraftsButton.bottomAnchor, constant: 2)
        inputTopWithoutDrafts = inputScrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 4)
        inputTopWithoutDrafts?.isActive = true
        return area
    }

    /// 権限モード、モデル、推論の強さのポップアップボタン（小さい標準のポップアップボタン）
    private func configureControls() {
        let popups: [(NSPopUpButton, String, String, Selector)] = [
            (modePopup, AgentStrings.permissionMode, Self.modePopupAccessibilityIdentifier, #selector(chooseMode(_:))),
            (modelPopup, AgentStrings.model, Self.modelPopupAccessibilityIdentifier, #selector(chooseModel(_:))),
            (effortPopup, AgentStrings.reasoningEffort, Self.effortPopupAccessibilityIdentifier, #selector(chooseEffort(_:))),
        ]
        for (popup, label, identifier, action) in popups {
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(label)
            popup.setAccessibilityIdentifier(identifier)
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            popup.isHidden = true
            controlsStack.addArrangedSubview(popup)
        }
        controlsStack.orientation = .horizontal
        controlsStack.spacing = 4
        controlsStack.detachesHiddenViews = true
        controlsStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        reloadAll(model.area?.conversation.items ?? [])
        apply(model.state)
        apply(model.controls)
        observe()
        observeReviewDrafts()
    }

    // MARK: - 購読

    private func observe() {
        let model = model
        if let area = model.area {
            conversationObservation = Task { [weak self] in
                for await conversation in Observations({ area.conversation }) {
                    guard let self else { return }
                    self.update(conversation.items)
                }
            }
            // 編集の提案の要約が届いたら、権限要求の行を作り直す（T68）
            proposalObservation = Task { [weak self] in
                for await _ in Observations({ model.proposalSummaries }) {
                    guard let self else { return }
                    self.refreshPermissionRows()
                }
            }
        }
        stateObservation = Task { [weak self] in
            for await state in Observations({ model.state }) {
                guard let self else { return }
                self.apply(state)
            }
        }
        controlsObservation = Task { [weak self] in
            for await controls in Observations({ model.controls }) {
                guard let self else { return }
                self.apply(controls)
            }
        }
    }

    /// 状態を当てる（知らせ、入力欄の有効・無効、空の案内）
    func apply(_ state: AgentPanelState) {
        if let banner = state.banner {
            let content = AgentPanelBannerPresentation.content(banner)
            bannerBox.isHidden = false
            bannerTitle.stringValue = content.title ?? ""
            bannerTitle.isHidden = content.title == nil
            bannerMessage.stringValue = content.message
            bannerIcon.isHidden = !content.isWarning
            if content.showsProgress {
                bannerProgress.startAnimation(nil)
            } else {
                bannerProgress.stopAnimation(nil)
            }
            bannerProgress.isHidden = !content.showsProgress
            bannerAction = banner.action
            bannerButton.title = content.actionTitle ?? ""
            bannerButton.isHidden = content.actionTitle == nil
            bannerBox.setAccessibilityLabel([content.title, content.message].compactMap(\.self).joined(separator: " "))
        } else {
            bannerBox.isHidden = true
            bannerProgress.stopAnimation(nil)
            bannerAction = nil
        }
        notRepositoryLabel.isHidden = !state.showsNotRepositoryNotice
        emptyState.isHidden = !state.showsEmptyState || !rows.isEmpty
        newSessionButton.isEnabled = state.canStartSession
        resumeSessionButton.isEnabled = state.canStartSession
        inputView.isEditable = state.banner != .restricted && state.banner != .unavailable
        sendButton.isEnabled = state.canSend
        updateReviewSending()
        // ターンの最中は、送信のボタンの場所に停止のボタンを出す（入力欄には書ける。AG-04）
        sendButton.isHidden = state.canStop
        stopButton.isHidden = !state.canStop
    }

    // MARK: - 会話の更新

    /// 項目を表示に当てる。並びが変わった（作り直した、項目が減った）ら全体を読み直し、そうでなければ増えた行を足し、
    /// 中身が変わった行だけを作り直す
    func update(_ items: [ConversationItem]) {
        model.loadProposalSummaries()
        let prefixMatches = items.count >= rows.count && zip(rows, items).allSatisfy { $0.id == $1.id }
        guard prefixMatches else {
            reloadAll(items)
            return
        }
        let wasAtBottom = isScrolledToBottom
        var changed = IndexSet()
        for index in rows.indices where rows[index].content != items[index].content {
            rows[index] = makeRow(items[index])
            changed.insert(index)
        }
        let appended = IndexSet(integersIn: rows.count..<items.count)
        for item in items[rows.count...] {
            rows.append(makeRow(item))
        }
        lastRebuiltRows = changed.union(appended)
        guard !changed.isEmpty || !appended.isEmpty else { return }
        tableView.beginUpdates()
        if !appended.isEmpty {
            tableView.insertRows(at: appended, withAnimation: [])
        }
        if !changed.isEmpty {
            tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
            tableView.noteHeightOfRows(withIndexesChanged: changed)
        }
        tableView.endUpdates()
        emptyState.isHidden = true
        for index in lastRebuiltRows {
            scheduleHighlight(row: index)
        }
        if wasAtBottom {
            scrollToBottom()
        }
    }

    private func reloadAll(_ items: [ConversationItem]) {
        model.loadProposalSummaries()
        highlightTasks.values.forEach { $0.cancel() }
        highlightTasks.removeAll()
        // 読み直すのは別の会話になったとき（新しいセッション、復元）。項目の ID は会話ごとに振り直すので、開いていた行を忘れる
        expandedItems.removeAll()
        rows = items.map(makeRow)
        lastRebuiltRows = IndexSet(integersIn: 0..<rows.count)
        tableView.reloadData()
        emptyState.isHidden = !rows.isEmpty || !model.state.showsEmptyState
        for index in rows.indices {
            scheduleHighlight(row: index)
        }
        scrollToBottom()
    }

    private func makeRow(_ item: ConversationItem) -> Row {
        makeRow(id: item.id, content: item.content)
    }

    private func makeRow(id: Int, content: ConversationItem.Content) -> Row {
        var proposal: ChatRowPresentation.ProposalInfo?
        if case .permissionRequest(let request, _) = content, let edit = model.proposal(for: request) {
            proposal = ChatRowPresentation.ProposalInfo(name: edit.path.name, summary: model.proposalSummaries[request.id])
        }
        let presentation = ChatRowPresentation.content(for: content, isExpanded: expandedItems.contains(id), links: links, proposal: proposal)
        return Row(id: id, content: content, presentation: presentation)
    }

    /// 権限要求の行のうち、本文が変わったもの（編集の提案の要約が届いた）を作り直す（T68）
    func refreshPermissionRows() {
        var changed = IndexSet()
        for index in rows.indices {
            guard case .permissionRequest = rows[index].content else { continue }
            let row = makeRow(id: rows[index].id, content: rows[index].content)
            guard !row.presentation.text.isEqual(to: rows[index].presentation.text) else { continue }
            rows[index] = row
            changed.insert(index)
        }
        guard !changed.isEmpty else { return }
        tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
        tableView.noteHeightOfRows(withIndexesChanged: changed)
    }

    /// 行の表示の内容（テスト用）
    func presentation(at index: Int) -> ChatRowContent {
        rows[index].presentation
    }

    // MARK: - 折りたたみ（T65）

    /// 行の折りたたみを開閉する。行を作り直して高さを知らせる
    func toggleExpansion(ofItemWithID id: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].presentation.disclosure != nil else { return }
        if expandedItems.contains(id) {
            expandedItems.remove(id)
        } else {
            expandedItems.insert(id)
        }
        rows[index] = makeRow(id: id, content: rows[index].content)
        lastRebuiltRows = [index]
        tableView.reloadData(forRowIndexes: [index], columnIndexes: IndexSet(integer: 0))
        tableView.noteHeightOfRows(withIndexesChanged: [index])
    }

    /// 行の折りたたみの状態（テスト用）
    func disclosure(at index: Int) -> ChatRowContent.Disclosure? {
        rows[index].presentation.disclosure
    }

    // MARK: - ファイルの参照（T65）

    /// リンクがワークスペースのファイルの参照なら、エディタで開く。開いたら真
    @discardableResult
    func openLink(_ link: Any) -> Bool {
        if let file = ChatRowPresentation.turnFile(forLink: link) {
            if let target = model.turnChangeTarget(turn: file.turn, fileIndex: file.fileIndex) {
                onShowTurnChange?(target)
            }
            return true
        }
        guard let location = links?.location(forLink: link) else { return false }
        onOpenLocation?(location)
        return true
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        // ファイルの参照でなければ（https など）、標準の扱い（既定のアプリで開く）に任せる
        openLink(link)
    }

    private var isScrolledToBottom: Bool {
        let visible = scrollView.contentView.documentVisibleRect
        return visible.maxY >= tableView.bounds.maxY - 4
    }

    private func scrollToBottom() {
        guard !rows.isEmpty else { return }
        tableView.scrollRowToVisible(rows.count - 1)
    }

    // MARK: - コードブロックの塗り分け

    /// 行のコードブロックを、少し待ってから塗る。待つ間に行が作り直されたら、前の塗りはやめる
    private func scheduleHighlight(row index: Int) {
        let row = rows[index]
        let blocks = ChatCodeHighlighter.blocks(in: row.presentation.text, codeBlocks: row.presentation.codeBlocks)
        highlightTasks[row.id]?.cancel()
        guard !blocks.isEmpty else {
            highlightTasks[row.id] = nil
            return
        }
        let highlighter = highlighter
        let content = row.content
        let id = row.id
        highlightTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: Self.highlightDelay)
            guard !Task.isCancelled else { return }
            let runs = await ChatCodeHighlighter.runs(for: blocks, highlighter: highlighter)
            guard let self, !Task.isCancelled else { return }
            self.applyHighlight(runs, toRowWithID: id, content: content)
        }
    }

    /// 塗った結果を当てる。高さは変わらない
    private func applyHighlight(_ runs: [ChatCodeHighlighter.ColorRun], toRowWithID id: Int, content: ConversationItem.Content) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].content == content, !runs.isEmpty else { return }
        let text = NSMutableAttributedString(attributedString: rows[index].presentation.text)
        ChatCodeHighlighter.apply(runs, to: text)
        rows[index].presentation.text = text
        highlightTasks[id] = nil
        if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? ChatRowCellView {
            cell.configure(rows[index].presentation)
        }
    }

    /// 塗り終わるのを待つ（テスト用）
    func waitForHighlights() async {
        while let (id, task) = highlightTasks.first {
            await task.value
            if highlightTasks[id] == task {
                highlightTasks[id] = nil
            }
        }
    }

    /// 行の本文（テスト用）
    func rowText(at index: Int) -> NSAttributedString {
        rows[index].presentation.text
    }

    var numberOfDisplayedRows: Int { rows.count }

    // MARK: - 高さ

    @objc private func clipViewFrameDidChange(_ notification: Notification) {
        let width = tableView.bounds.width
        guard abs(width - measuredWidth) > 0.5, !rows.isEmpty else { return }
        measuredWidth = width
        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let width = max(tableView.bounds.width, scrollView.contentView.bounds.width, 1)
        if let cached = rows[row].height, cached.width == width {
            return cached.value
        }
        let height = ChatRowLayout.height(of: rows[row].presentation, rowWidth: width)
        rows[row].height = (width, height)
        return height
    }

    // MARK: - NSTableViewDataSource、NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: ChatRowCellView.identifier, owner: self) as? ChatRowCellView ?? ChatRowCellView()
        cell.configure(rows[row].presentation)
        cell.bodyView.delegate = self
        let id = rows[row].id
        cell.onToggleDisclosure = { [weak self] in
            self?.toggleExpansion(ofItemWithID: id)
        }
        cell.onPermissionChoice = { [weak self] choice in
            self?.choose(choice, forItemWithID: id)
        }
        cell.onShowProposalDiff = { [weak self] in
            self?.showProposal(forItemWithID: id)
        }
        cell.onShowSessionChanges = { [weak self] in
            self?.showSessionChanges()
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    // MARK: - 操作

    @objc private func performBannerAction(_ sender: Any?) {
        switch bannerAction {
        case .trustFolder:
            NSApp.sendAction(#selector(WorkspaceWindowController.trustWorkspace(_:)), to: nil, from: sender)
        case .checkAgain:
            model.detect()
        case nil:
            break
        }
    }

    @objc func startNewSession(_ sender: Any?) {
        Task { await model.startNewSession() }
    }

    @objc func sendMessage(_ sender: Any?) {
        submit()
    }

    @objc func stopTurn(_ sender: Any?) {
        stopTask = Task { await model.stop() }
    }

    /// 動いている停止（テストで終わりを待つ）
    private(set) var stopTask: Task<Void, Never>?

    /// 参照を入力欄に入れ、入力欄にフォーカスを移す（メニュー、ツリーからの添付。T66）
    func addReferences(_ references: [FileReference]) {
        guard !references.isEmpty, inputView.isEditable else { return }
        focusInput()
        inputView.insertReferences(references)
    }

    /// 入力欄の本文を送る。メンションは参照にする（T66）。送れたら入力欄を空にする
    private func submit() {
        let text = inputView.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, model.state.canSend else { return }
        let contents = mentions?.contents(of: text) ?? [.text(text)]
        inputView.string = ""
        inputView.didChangeText()
        sendTask = Task { [weak self] in
            guard let self else { return }
            if !(await self.model.send(contents)) {
                // 送れなかったら本文を戻す。送っている間に書いた下書きは消さず、その前に置く
                self.inputView.string = Self.restoredDraft(failed: text, current: self.inputView.string)
                self.inputView.didChangeText()
            }
        }
    }

    /// 送れなかった本文を戻した後の入力欄の本文。今の下書きがあれば、送れなかった本文の後に空行を挟んで続ける
    static func restoredDraft(failed: String, current: String) -> String {
        current.isEmpty ? failed : failed + "\n\n" + current
    }

    /// 動いている送信（テストで終わりを待つ）
    private(set) var sendTask: Task<Void, Never>?

    // MARK: - 権限要求（AG-06。T67）

    /// 権限要求の行のボタン。拒否は理由を尋ねてから送る
    func choose(_ choice: PermissionChoice, forItemWithID id: Int) {
        guard let row = rows.first(where: { $0.id == id }),
              case .permissionRequest(let request, .pending) = row.content else { return }
        respond(to: request, with: choice)
    }

    /// 応答を待っている最初の権限要求に応える（メニューの項目）
    func respondToPendingPermission(_ choice: PermissionChoice) {
        guard let request = model.pendingPermissionRequest, PermissionChoice.choices(for: request).contains(choice) else { return }
        respond(to: request, with: choice)
    }

    private func respond(to request: PermissionRequest, with choice: PermissionChoice) {
        let model = model
        respondTask = Task { [weak self] in
            var reason: String?
            if choice == .deny {
                guard let self, let answer = await self.asksDenyReason() else { return }
                reason = answer
            }
            await model.respond(to: request.id, with: choice.decision(reason: reason))
        }
    }

    // MARK: - 編集の提案（AG-07。T68）

    /// 行の「差分を表示」。応答を待っている編集の提案のタブを開く
    func showProposal(forItemWithID id: Int) {
        guard let row = rows.first(where: { $0.id == id }), case .permissionRequest(let request, .pending) = row.content,
              let proposal = model.proposal(for: request) else { return }
        onShowProposal?(proposal)
    }

    /// 提案のタブの「承認」「拒否…」。要求がもう待っていなければ何もしない
    func respondToProposal(_ id: PermissionRequestID, with choice: PermissionChoice) {
        guard let request = model.pendingPermissionRequest(withID: id), PermissionChoice.choices(for: request).contains(choice) else { return }
        respond(to: request, with: choice)
    }

    /// 提案のタブの「編集して承認…」（M10）。直した内容で承認する。直していなければ提案のまま承認する。
    /// 要求がもう待っていなければ（尋ねている間に片付いたときも）何もしない
    func reviseAndApproveProposal(_ id: PermissionRequestID) {
        guard let request = model.pendingPermissionRequest(withID: id), let proposal = model.proposal(for: request) else { return }
        let model = model
        respondTask = Task { [weak self] in
            guard let self, let text = await self.asksRevisedText(proposal),
                  model.pendingPermissionRequest(withID: id) != nil else { return }
            await model.respond(to: id, with: .allow(always: false, revisedEdit: proposal.revised(text)))
        }
    }

    // MARK: - ターンの差分（T70）

    /// 「このセッション全体の変更を表示」。最初のファイルのタブを開く
    func showSessionChanges() {
        sessionChangesTask?.cancel()
        sessionChangesTask = Task { [weak self] in
            guard let self, let target = await self.model.sessionChangeTarget(), !Task.isCancelled else { return }
            self.onShowTurnChange?(target)
        }
    }

    /// 動いている「このセッション全体の変更を表示」（テストで終わりを待つ）
    private(set) var sessionChangesTask: Task<Void, Never>?

    /// 動いている応答（テストで終わりを待つ）
    private(set) var respondTask: Task<Void, Never>?

    /// 拒否の理由を、ウィンドウのシートの警告で尋ねる（理由の欄つき）。取りやめなら nil
    static func askDenyReason(in window: NSWindow?) async -> String? {
        let alert = NSAlert()
        alert.messageText = AgentStrings.denyTitle
        alert.informativeText = AgentStrings.denyMessage
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 22))
        field.placeholderString = AgentStrings.denyReasonPlaceholder
        field.setAccessibilityIdentifier(denyReasonFieldAccessibilityIdentifier)
        alert.accessoryView = field
        alert.addButton(withTitle: AgentStrings.denyConfirm)
        alert.addButton(withTitle: AgentStrings.cancel)
        alert.window.initialFirstResponder = field
        let response: NSApplication.ModalResponse
        if let window {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        return response == .alertFirstButtonReturn ? field.stringValue : nil
    }

    // MARK: - モードとモデル（AG-08、AG-09。T67）

    /// 選択の状態を当てる
    func apply(_ controls: AgentControlsState) {
        fill(modePopup, with: controls.mode, disabledTip: AgentStrings.modeFixed)
        fill(modelPopup, with: controls.model, disabledTip: nil)
        fill(effortPopup, with: controls.effort, disabledTip: AgentStrings.effortFixed)
    }

    private func fill(_ popup: NSPopUpButton, with choice: AgentControlsState.Choice, disabledTip: String?) {
        popup.isHidden = choice.isHidden
        let titles = choice.items.map(\.title)
        if popup.itemTitles != titles || popup.itemArray.map({ $0.representedObject as? String }) != choice.items.map(\.id) {
            popup.removeAllItems()
            for item in choice.items {
                popup.addItem(withTitle: item.title)
                popup.lastItem?.representedObject = item.id
                if item.needsWarning {
                    popup.lastItem?.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
                }
            }
        }
        if let index = choice.items.firstIndex(where: { $0.id == choice.selected }) {
            popup.selectItem(at: index)
        }
        popup.isEnabled = choice.isEnabled
        popup.toolTip = choice.isEnabled ? nil : disabledTip
    }

    @objc func chooseMode(_ sender: NSPopUpButton) {
        let controls = model.controls
        let index = sender.indexOfSelectedItem
        guard controls.mode.items.indices.contains(index) else { return }
        let item = controls.mode.items[index]
        guard item.id != controls.mode.selected, item.id != AgentControlsState.unknownID else {
            apply(controls)
            return
        }
        let model = model
        controlTask = Task { [weak self] in
            if item.needsWarning {
                guard let self, await self.confirmsSkippingPermissions(item.title) else {
                    self?.apply(model.controls)
                    return
                }
            }
            await model.setMode(item.id)
            self?.apply(model.controls)
        }
    }

    @objc func chooseModel(_ sender: NSPopUpButton) {
        let controls = model.controls
        guard controls.model.items.indices.contains(sender.indexOfSelectedItem) else { return }
        let id = controls.model.items[sender.indexOfSelectedItem].id
        guard id != controls.model.selected, id != AgentControlsState.unknownID else {
            apply(controls)
            return
        }
        let model = model
        controlTask = Task { [weak self] in
            await model.setModel(id, effort: controls.effort.knownSelection)
            self?.apply(model.controls)
        }
    }

    @objc func chooseEffort(_ sender: NSPopUpButton) {
        let controls = model.controls
        guard controls.effort.items.indices.contains(sender.indexOfSelectedItem), let modelID = controls.model.knownSelection else { return }
        let effort = controls.effort.items[sender.indexOfSelectedItem].id
        guard effort != controls.effort.selected, effort != AgentControlsState.unknownID else {
            apply(controls)
            return
        }
        let model = model
        controlTask = Task { [weak self] in
            await model.setModel(modelID, effort: effort)
            self?.apply(model.controls)
        }
    }

    /// 動いている切り替え（テストで終わりを待つ）
    private(set) var controlTask: Task<Void, Never>?

    /// 権限確認を省略するモードの警告を、ウィンドウのシートで出す。切り替えるなら true
    static func confirmSkippingPermissions(mode: String, in window: NSWindow?) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = AgentStrings.skipModeTitle(mode)
        alert.informativeText = AgentStrings.skipModeMessage
        let confirm = alert.addButton(withTitle: AgentStrings.skipModeConfirm)
        confirm.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: AgentStrings.cancel)
        // 既定のボタンは取りやめ（Return で危ない方を選ばない）
        confirm.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        let response: NSApplication.ModalResponse
        if let window {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        return response == .alertFirstButtonReturn
    }

    /// 入力欄にフォーカスを移す
    func focusInput() {
        view.window?.makeFirstResponder(inputView)
    }
}

extension AgentPanelViewController: NSTextViewDelegate {}
