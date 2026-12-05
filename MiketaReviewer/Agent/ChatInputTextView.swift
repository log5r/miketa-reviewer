import AgentKit
import AppKit
import WorkspaceKit

/// 対話パネルの入力欄で送るキー（AG-04、SET-06。設定は `AppSettings.agentSendKey`）
enum AgentSendKey: String, CaseIterable {
    /// Return で送り、⇧Return と ⌥Return で改行する
    case `return`
    /// ⌘Return で送り、Return で改行する
    case commandReturn
}

/// 対話パネルの入力欄（設計書 2.3。AG-04、AG-05、FT-07。T64、T66）。
///
/// - 送信: 送るキーは設定（`sendKey`）で選ぶ。変換中（`hasMarkedText()` が真）の Return は確定に使い、送らない
/// - 参照: `@` に続けて書くと、ファイル名の索引から補完の候補を出す（標準の補完の一覧）。ワークスペースのファイルと
///   フォルダのメンションは色を変える。ツリーとファインダーからのドラッグ、メニューからの添付でメンションを入れる
final class ChatInputTextView: NSTextView {
    /// UI テストで入力欄を探すための識別子（NFR-09）
    static let accessibilityIdentifierValue = "agent-message-field"
    /// 補完の候補を探すまでの待ち（打つたびに探さない）
    static let completionDelay: Duration = .milliseconds(80)

    /// 送るときに呼ぶ
    var onSubmit: (@MainActor () -> Void)?
    /// 送るキー（設定を読む）
    var sendKey: @MainActor () -> AgentSendKey = { .return }
    /// メンションの補完と解決。nil なら補完しない
    var mentions: ChatMentionSource? {
        didSet { highlightMentions() }
    }
    /// 本文が空のときに出す案内
    var placeholder: String = "" {
        didSet { needsDisplay = true }
    }

    /// 補完の候補（`@` の後に入れる文字列）と、それを探したときの範囲
    private var completionCandidates: (range: NSRange, items: [String])?
    private var completionTask: Task<Void, Never>?
    /// 補完の候補を入れている最中（入れた文字で探し直さない）
    private var isInsertingCompletion = false

    convenience init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        isRichText = false
        importsGraphics = false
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

    isolated deinit {
        completionTask?.cancel()
    }

    // MARK: - 送信（AG-04）

    /// Return の扱い
    enum ReturnAction: Equatable {
        case send
        case newline
    }

    /// Return（と修飾キー）で送るか改行するか。変換中は改行（確定）として扱い、送らない
    static func returnAction(modifiers: NSEvent.ModifierFlags, sendKey: AgentSendKey, hasMarkedText: Bool) -> ReturnAction {
        if hasMarkedText { return .newline }
        let modifiers = modifiers.intersection([.shift, .option, .command, .control])
        switch sendKey {
        case .return:
            return modifiers.isEmpty || modifiers == .command ? .send : .newline
        case .commandReturn:
            return modifiers == .command ? .send : .newline
        }
    }

    override func insertNewline(_ sender: Any?) {
        let modifiers = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
        switch Self.returnAction(modifiers: modifiers, sendKey: sendKey(), hasMarkedText: hasMarkedText()) {
        case .send: onSubmit?()
        case .newline: super.insertNewline(sender)
        }
    }

    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        super.insertNewline(sender)
    }

    /// ⌘Return はキーの割り当てがなく `insertNewline(_:)` に届かないので、ここで受ける
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if window?.firstResponder === self, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76,
           Self.returnAction(modifiers: modifiers, sendKey: sendKey(), hasMarkedText: hasMarkedText()) == .send {
            onSubmit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - 参照の挿入（AG-05、FT-07、DF-16）

    /// 参照のメンションを挿入位置に入れる（選択があれば置き換える）。前後が語なら空白で区切る。アンドゥできる
    func insertReferences(_ references: [FileReference], at location: Int? = nil) {
        guard !references.isEmpty else { return }
        if let location {
            setSelectedRange(NSRange(location: min(location, (string as NSString).length), length: 0))
        }
        let range = selectedRange()
        let text = string as NSString
        var mention = references.map(PromptMentions.mention(for:)).joined(separator: " ")
        if range.location > 0, let scalar = Unicode.Scalar(text.character(at: range.location - 1)),
           !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            mention = " " + mention
        }
        let end = NSMaxRange(range)
        if end >= text.length || !(Unicode.Scalar(text.character(at: end)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false) {
            mention += " "
        }
        insertText(mention, replacementRange: range)
    }

    // MARK: - ドラッグ（FT-07）

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + [FileTreePasteboard.treeItemType, .fileURL]
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let operation = super.draggingEntered(sender)
        return acceptsReferences(from: sender) ? .copy : operation
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let operation = super.draggingUpdated(sender)
        return acceptsReferences(from: sender) ? .copy : operation
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let references = mentions?.references(in: sender.draggingPasteboard), !references.isEmpty else {
            return super.performDragOperation(sender)
        }
        let point = convert(sender.draggingLocation, from: nil)
        window?.makeFirstResponder(self)
        insertReferences(references, at: characterIndexForInsertion(at: point))
        return true
    }

    private func acceptsReferences(from sender: any NSDraggingInfo) -> Bool {
        isEditable && !(mentions?.references(in: sender.draggingPasteboard).isEmpty ?? true)
    }

    // MARK: - 補完（AG-05、NAV-01）

    override var rangeForUserCompletion: NSRange {
        partialMentionRange ?? super.rangeForUserCompletion
    }

    /// 挿入位置の直前の、書きかけのメンションの `@` の後の範囲
    private var partialMentionRange: NSRange? {
        let selection = selectedRange()
        guard selection.length == 0, mentions != nil else { return nil }
        return PromptMentions.partialMention(in: string, at: selection.location)
    }

    override func completions(forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>) -> [String]? {
        guard let partial = partialMentionRange, partial == charRange else {
            return super.completions(forPartialWordRange: charRange, indexOfSelectedItem: index)
        }
        guard let candidates = completionCandidates, candidates.range == charRange else {
            scheduleCompletion(showsImmediately: true)
            return nil
        }
        index.pointee = 0
        return candidates.items
    }

    override func insertCompletion(_ word: String, forPartialWordRange charRange: NSRange, movement: Int, isFinal flag: Bool) {
        isInsertingCompletion = true
        defer { isInsertingCompletion = false }
        super.insertCompletion(word, forPartialWordRange: charRange, movement: movement, isFinal: flag)
        guard flag, movement != NSTextMovement.cancel.rawValue else { return }
        completionCandidates = nil
        // 決めた候補の後に空白を入れる（フォルダは続けて中を探せるように入れない）
        if !word.hasSuffix("/"), !word.hasSuffix("/\"") {
            insertText(" ", replacementRange: selectedRange())
        }
    }

    /// 書きかけのメンションがあれば、少し待ってから候補を探し、補完の一覧を出す
    private func scheduleCompletion(showsImmediately: Bool = false) {
        completionTask?.cancel()
        guard let mentions, let range = partialMentionRange, range.length > 0 else {
            completionCandidates = nil
            return
        }
        let query = (string as NSString).substring(with: range)
        completionTask = Task { [weak self] in
            if !showsImmediately {
                try? await Task.sleep(for: Self.completionDelay)
            }
            guard !Task.isCancelled else { return }
            let items = await mentions.completions(for: query)
            guard let self, !Task.isCancelled, self.partialMentionRange == range else { return }
            self.completionCandidates = (range, items)
            if !items.isEmpty {
                self.complete(nil)
            }
        }
    }

    /// 補完を探し終えるのを待つ（テスト用）
    func waitForCompletion() async {
        await completionTask?.value
    }

    /// 今の補完の候補（テスト用）
    var currentCompletionCandidates: [String]? {
        completionCandidates?.items
    }

    // MARK: - 変化

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        highlightMentions()
        if !isInsertingCompletion {
            scheduleCompletion()
        }
    }

    /// ワークスペースのファイルとフォルダを指すメンションの色を変える（表示だけの属性。本文は変えない）
    private func highlightMentions() {
        guard let layoutManager else { return }
        let whole = NSRange(location: 0, length: (string as NSString).length)
        layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        guard let mentions else { return }
        for match in PromptMentions.matches(in: string) where mentions.resolve(match.path) != nil {
            layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.linkColor, forCharacterRange: match.range)
        }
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
