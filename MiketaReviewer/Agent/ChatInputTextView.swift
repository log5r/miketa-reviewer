import AppKit

/// 対話パネルの入力欄（設計書 2.3。AG-04）。
///
/// Return で送り、⇧Return と ⌥Return で改行する。変換中（`hasMarkedText()` が真）の Return は確定に使い、送らない。
/// 参照の添付と送信の履歴は T66 で足す
final class ChatInputTextView: NSTextView {
    /// UI テストで入力欄を探すための識別子（NFR-09）
    static let accessibilityIdentifierValue = "agent-message-field"

    /// Return で送るときに呼ぶ
    var onSubmit: (@MainActor () -> Void)?
    /// 本文が空のときに出す案内
    var placeholder: String = "" {
        didSet { needsDisplay = true }
    }

    convenience init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        font = ChatMarkdown.bodyFont
        textColor = .textColor
        drawsBackground = false
        textContainerInset = NSSize(width: 4, height: 6)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = .width
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        setAccessibilityLabel(AgentStrings.messageField)
    }

    /// Return の扱い。変換中は送らない。⇧ か ⌥ を押していれば改行する
    override func insertNewline(_ sender: Any?) {
        let modifiers = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        if hasMarkedText() || modifiers.contains(.shift) || modifiers.contains(.option) {
            super.insertNewline(sender)
            return
        }
        onSubmit?()
    }

    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        super.insertNewline(sender)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let origin = NSPoint(x: textContainerInset.width + padding, y: textContainerInset.height)
        NSAttributedString(string: placeholder, attributes: [
            .font: font ?? ChatMarkdown.bodyFont,
            .foregroundColor: NSColor.placeholderTextColor,
        ]).draw(at: origin)
    }
}
