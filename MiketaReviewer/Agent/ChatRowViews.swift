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

    /// 本文の幅
    static func textWidth(rowWidth: CGFloat, style: ChatRowContent.Style) -> CGFloat {
        let padding = style == .user ? bubblePadding * 2 : 0
        return max(rowWidth - horizontalInset * 2 - padding, 20)
    }

    /// 行の高さ
    static func height(of text: NSAttributedString, style: ChatRowContent.Style, rowWidth: CGFloat) -> CGFloat {
        let padding = style == .user ? bubblePadding * 2 : 0
        return ceil(textHeight(text, width: textWidth(rowWidth: rowWidth, style: style))) + padding + verticalInset * 2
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
        }
    }

    let bodyView = ChatTextView()
    private let bubble = NSView()
    private(set) var style: ChatRowContent.Style = .agent

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier
        bubble.wantsLayer = true
        bubble.layer?.cornerRadius = ChatRowLayout.bubbleCornerRadius
        addSubview(bubble)
        addSubview(bodyView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(_ content: ChatRowContent) {
        style = content.style
        bubble.isHidden = content.style != .user
        bodyView.setText(content.text)
        bodyView.setAccessibilityIdentifier(Self.accessibilityIdentifier(content.style))
        if content.style == .user {
            bodyView.setAccessibilityLabel(AgentStrings.you)
        } else {
            bodyView.setAccessibilityLabel(nil)
        }
        needsLayout = true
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
            bodyView.frame = outer
        }
    }
}
