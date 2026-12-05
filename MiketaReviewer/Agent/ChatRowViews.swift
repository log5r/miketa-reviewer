import AppKit

/// 会話の行の寄せと高さ（設計書 2.3）。高さは、セルの本文と同じ TextKit 1 の設定で測る
@MainActor
enum ChatRowLayout {
    /// 行の左右の余白
    static let horizontalInset: CGFloat = 12
    /// 行の上下の余白
    static let verticalInset: CGFloat = 5
    /// 利用者の発言の背景の内側の余白
    static let bubblePadding: CGFloat = 8
    static let bubbleCornerRadius: CGFloat = 8
    /// 折りたためる行の、開閉の三角の幅（本文はその右から）
    static let disclosureWidth: CGFloat = 16
    /// 権限要求のボタンの列の高さと、本文との間（T67）
    static let choiceRowHeight: CGFloat = 24
    static let choiceRowSpacing: CGFloat = 6

    /// 本文の左の余白（行の左右の余白の内側）
    static func textLeading(_ content: ChatRowContent) -> CGFloat {
        (content.style == .user ? bubblePadding : 0) + (content.disclosure != nil ? disclosureWidth : 0)
    }

    /// 本文の幅
    static func textWidth(rowWidth: CGFloat, content: ChatRowContent) -> CGFloat {
        let trailing = content.style == .user ? bubblePadding : 0
        return max(rowWidth - horizontalInset * 2 - textLeading(content) - trailing, 20)
    }

    /// 行の高さ
    static func height(of content: ChatRowContent, rowWidth: CGFloat) -> CGFloat {
        let padding = content.style == .user ? bubblePadding * 2 : 0
        let choices = content.hasButtons ? choiceRowSpacing + choiceRowHeight : 0
        return ceil(textHeight(content.text, width: textWidth(rowWidth: rowWidth, content: content))) + padding + choices + verticalInset * 2
    }

    private static let storage = NSTextStorage()
    private static let layoutManager: NSLayoutManager = {
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        return manager
    }()
    private static let container: NSTextContainer = {
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        return container
    }()

    /// 本文の高さ（`width` で折り返す）
    static func textHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        let manager = layoutManager
        container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        storage.setAttributedString(text)
        manager.ensureLayout(for: container)
        let height = manager.usedRect(for: container).height
        storage.setAttributedString(NSAttributedString())
        return max(height, ceil(ChatMarkdown.bodyFont.boundingRectForFont.height * 0.8))
    }
}

/// 会話の本文。選択できる読み取り専用のテキストビュー（設計書 2.3）。高さは行が決める
final class ChatTextView: NSTextView {
    convenience init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
    }

    /// 本文を差し替える。同じ本文なら何もしない（選択を保つ）
    func setText(_ text: NSAttributedString) {
        guard let textStorage, !textStorage.isEqual(to: text) else { return }
        textStorage.setAttributedString(text)
    }

}

/// 会話の 1 行（設計書 2.3）。利用者の発言には背景を付ける
final class ChatRowCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("agent-chat-row")
    /// UI テストで行の本文を探すための識別子（NFR-09）
    static func accessibilityIdentifier(_ style: ChatRowContent.Style) -> String {
        switch style {
        case .user: "agent-row-user"
        case .agent: "agent-row-agent"
        case .secondary: "agent-row-secondary"
        case .notice: "agent-row-notice"
        case .permission: "agent-row-permission"
        }
    }

    /// 権限要求のボタンの識別子（UI テスト。NFR-09）
    static func choiceAccessibilityIdentifier(_ choice: PermissionChoice) -> String {
        switch choice {
        case .allowOnce: "agent-permission-allow-once"
        case .allowAlways: "agent-permission-allow-always"
        case .deny: "agent-permission-deny"
        }
    }

    static let disclosureAccessibilityIdentifier = "agent-row-disclosure"
    /// 編集の提案の「差分を表示」（T68）
    static let showProposalDiffAccessibilityIdentifier = "agent-permission-show-diff"
    /// 「差分を表示」のボタンの印（選択肢の番号と重ならない値）
    private static let showDiffTag = -1
    static let sessionChangesAccessibilityIdentifier = "agent-turn-session-changes"
    private static let sessionChangesTag = -2

    let bodyView = ChatTextView()
    /// 折りたためる行の開閉の三角（標準の開閉ボタン）。押すと `onToggleDisclosure` を呼ぶ
    let disclosureButton = NSButton(title: "", target: nil, action: nil)
    private let bubble = NSView()
    private(set) var content = ChatRowContent(style: .agent, text: NSAttributedString())
    var style: ChatRowContent.Style { content.style }
    var onToggleDisclosure: (@MainActor () -> Void)?
    /// 権限要求のボタンを押したときに呼ぶ（T67）
    var onPermissionChoice: (@MainActor (PermissionChoice) -> Void)?
    /// 編集の提案の「差分を表示」を押したときに呼ぶ（T68）
    var onShowProposalDiff: (@MainActor () -> Void)?
    /// ターンの要約の「このセッション全体の変更を表示」（T70）
    var onShowSessionChanges: (@MainActor () -> Void)?
    /// 権限要求のボタンの列（標準のプッシュボタン）
    let choiceStack = NSStackView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        bubble.wantsLayer = true
        bubble.layer?.cornerRadius = ChatRowLayout.bubbleCornerRadius
        disclosureButton.bezelStyle = .disclosure
        disclosureButton.setButtonType(.pushOnPushOff)
        disclosureButton.imagePosition = .imageOnly
        disclosureButton.target = self
        disclosureButton.action = #selector(toggleDisclosure(_:))
        disclosureButton.setAccessibilityIdentifier(Self.disclosureAccessibilityIdentifier)
        choiceStack.orientation = .horizontal
        choiceStack.spacing = 8
        choiceStack.alignment = .centerY
        addSubview(bubble)
        addSubview(disclosureButton)
        addSubview(bodyView)
        addSubview(choiceStack)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(_ content: ChatRowContent) {
        self.content = content
        bubble.isHidden = content.style != .user
        disclosureButton.isHidden = content.disclosure == nil
        disclosureButton.state = content.disclosure == .expanded ? .on : .off
        disclosureButton.setAccessibilityLabel(content.disclosure == .expanded ? AgentStrings.hideDetails : AgentStrings.showDetails)
        bodyView.setText(content.text)
        updateChoiceButtons(
            content.permissionChoices, showsProposalDiff: content.showsProposalDiff, showsSessionChanges: content.showsSessionChanges
        )
        bodyView.setAccessibilityIdentifier(Self.accessibilityIdentifier(content.style))
        if content.style == .user {
            bodyView.setAccessibilityLabel(AgentStrings.you)
        } else {
            bodyView.setAccessibilityLabel(nil)
        }
        needsLayout = true
    }

    @objc private func toggleDisclosure(_ sender: Any?) {
        onToggleDisclosure?()
    }

    /// 権限要求のボタンを選択肢に合わせる。編集の提案があれば、先頭に「差分を表示」を置く（T68）。
    /// 同じ並びなら作り直さない
    private func updateChoiceButtons(_ choices: [PermissionChoice], showsProposalDiff: Bool, showsSessionChanges: Bool) {
        let tags = (showsSessionChanges ? [Self.sessionChangesTag] : []) + (showsProposalDiff ? [Self.showDiffTag] : [])
            + choices.map(Self.tag)
        choiceStack.isHidden = tags.isEmpty
        let current = choiceStack.arrangedSubviews.compactMap { ($0 as? NSButton)?.tag }
        guard current != tags else { return }
        choiceStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if showsSessionChanges {
            let button = makeButton(AgentStrings.showSessionChanges, action: #selector(showSessionChanges(_:)))
            button.tag = Self.sessionChangesTag
            button.setAccessibilityIdentifier(Self.sessionChangesAccessibilityIdentifier)
            choiceStack.addArrangedSubview(button)
        }
        if showsProposalDiff {
            let button = makeButton(AgentStrings.showDiff, action: #selector(showProposalDiff(_:)))
            button.tag = Self.showDiffTag
            button.setAccessibilityIdentifier(Self.showProposalDiffAccessibilityIdentifier)
            choiceStack.addArrangedSubview(button)
        }
        for choice in choices {
            let button = makeButton(choice.title, action: #selector(choosePermission(_:)))
            button.tag = Self.tag(choice)
            button.setAccessibilityIdentifier(Self.choiceAccessibilityIdentifier(choice))
            choiceStack.addArrangedSubview(button)
        }
    }

    private func makeButton(_ title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .push
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return button
    }

    @objc private func showProposalDiff(_ sender: NSButton) {
        onShowProposalDiff?()
    }

    @objc private func showSessionChanges(_ sender: NSButton) {
        onShowSessionChanges?()
    }

    private static func tag(_ choice: PermissionChoice) -> Int {
        PermissionChoice.allCases.firstIndex(of: choice) ?? 0
    }

    @objc private func choosePermission(_ sender: NSButton) {
        guard PermissionChoice.allCases.indices.contains(sender.tag) else { return }
        onPermissionChoice?(PermissionChoice.allCases[sender.tag])
    }

    /// 権限要求のボタン（テスト用）
    var choiceButtons: [NSButton] {
        choiceStack.arrangedSubviews.compactMap { $0 as? NSButton }.filter { $0.tag >= 0 }
    }

    /// 「差分を表示」のボタン（テスト用）。出していなければ nil
    var showProposalDiffButton: NSButton? {
        choiceStack.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.tag == Self.showDiffTag }
    }

    /// 「このセッション全体の変更を表示」のボタン（テスト用）。出していなければ nil
    var sessionChangesButton: NSButton? {
        choiceStack.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.tag == Self.sessionChangesTag }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bubble.layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
        }
    }

    override func layout() {
        super.layout()
        let inset = ChatRowLayout.horizontalInset
        let vertical = ChatRowLayout.verticalInset
        let outer = bounds.insetBy(dx: inset, dy: vertical)
        if style == .user {
            bubble.frame = outer
            effectiveAppearance.performAsCurrentDrawingAppearance {
                bubble.layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
            }
            bodyView.frame = outer.insetBy(dx: ChatRowLayout.bubblePadding, dy: ChatRowLayout.bubblePadding)
        } else {
            let leading = ChatRowLayout.textLeading(content)
            var text = NSRect(x: outer.minX + leading, y: outer.minY, width: max(outer.width - leading, 0), height: outer.height)
            if !choiceStack.isHidden {
                // ボタンの列は本文の下
                let row = ChatRowLayout.choiceRowHeight + ChatRowLayout.choiceRowSpacing
                text.size.height = max(outer.height - row, 0)
                if !isFlipped { text.origin.y = outer.minY + row }
                let y = isFlipped ? outer.maxY - ChatRowLayout.choiceRowHeight : outer.minY
                choiceStack.frame = NSRect(x: text.minX, y: y, width: text.width, height: ChatRowLayout.choiceRowHeight)
            }
            bodyView.frame = text
        }
        if !disclosureButton.isHidden {
            // 三角は本文の 1 行目の中ほどに置く
            let size = disclosureButton.intrinsicContentSize
            let lineHeight = ChatRowPresentation.secondaryFont.boundingRectForFont.height
            let y = isFlipped ? outer.minY + (lineHeight - size.height) / 2 : outer.maxY - (lineHeight + size.height) / 2
            disclosureButton.frame = NSRect(x: outer.minX, y: y, width: size.width, height: size.height)
        }
    }
}
