import AppKit

/// 行へ移動（仕様 ED-03、設計書 2.3）の入力を受けるシート。
///
/// 見出し、行番号の欄、受け付ける範囲の説明、「キャンセル」（Esc）と「移動」（既定のボタン、Return）からなる。
/// 「移動」は入力が行番号として正しいとき（`LineJumpTarget.parse(_:lineCount:)` が `.line` を返すとき）だけ有効にする。
/// 出す側は `window` をシートとして出し、戻り値が `.OK` なら `chosenLine` の行へ移る。
final class LineJumpSheetController: NSWindowController, NSTextFieldDelegate {
    /// UI テストで探すための識別子（NFR-09）
    static let windowIdentifier = "jump-to-line-sheet"
    static let fieldIdentifier = "jump-to-line-field"
    static let jumpButtonIdentifier = "jump-to-line-button"
    static let cancelButtonIdentifier = "jump-to-line-cancel-button"

    /// 文書の行数
    let lineCount: Int
    let field = NSTextField()
    let jumpButton: NSButton
    let cancelButton: NSButton
    /// いまの入力を解釈した結果
    private(set) var target: LineJumpTarget
    /// シートとして出していないときに、閉じ方を受け取る（テスト）
    var onEnd: ((NSApplication.ModalResponse) -> Void)?

    /// - Parameters:
    ///   - lineCount: 文書の行数（1 以上）
    ///   - currentLine: 挿入位置の行（0 始まり）。欄の初期値にし、全体を選んでおく
    init(lineCount: Int, currentLine: Int?) {
        self.lineCount = max(lineCount, 1)
        jumpButton = NSButton(title: LineJumpStrings.jump, target: nil, action: nil)
        cancelButton = NSButton(title: LineJumpStrings.cancel, target: nil, action: nil)
        let initialText = currentLine.map { String($0 + 1) } ?? ""
        target = LineJumpTarget.parse(initialText, lineCount: self.lineCount)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.title = LineJumpStrings.title
        window.setAccessibilityIdentifier(Self.windowIdentifier)
        super.init(window: window)

        field.stringValue = initialText
        buildContent(in: window)
        updateJumpButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func buildContent(in window: NSWindow) {
        let titleLabel = NSTextField(labelWithString: LineJumpStrings.title)
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        field.placeholderString = LineJumpStrings.fieldLabel
        field.delegate = self
        field.setAccessibilityLabel(LineJumpStrings.fieldLabel)
        field.setAccessibilityIdentifier(Self.fieldIdentifier)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let hintLabel = NSTextField(wrappingLabelWithString: LineJumpStrings.hint(lineCount: lineCount))
        hintLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hintLabel.textColor = .secondaryLabelColor
        // 欄の説明として読ませる
        field.setAccessibilityHelp(hintLabel.stringValue)

        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityIdentifier(Self.cancelButtonIdentifier)
        jumpButton.target = self
        jumpButton.action = #selector(jump(_:))
        jumpButton.keyEquivalent = "\r"
        jumpButton.setAccessibilityIdentifier(Self.jumpButtonIdentifier)

        let buttons = NSStackView(views: [cancelButton, jumpButton])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        // 2 つのボタンを同じ幅にする（標準のダイアログと同じ）
        cancelButton.widthAnchor.constraint(equalTo: jumpButton.widthAnchor).isActive = true
        cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        let stack = NSStackView(views: [titleLabel, field, hintLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(16, after: hintLabel)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 320),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            hintLabel.widthAnchor.constraint(equalTo: field.widthAnchor),
            buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -20),
        ])
        window.contentView = content
        window.initialFirstResponder = field
    }

    /// 選ばれた行（0 始まり）。入力が正しくなければ nil
    var chosenLine: Int? {
        if case .line(let line) = target { line } else { nil }
    }

    // MARK: - 操作

    /// 「移動」（Return）
    @objc func jump(_ sender: Any?) {
        updateTarget()
        guard chosenLine != nil else {
            NSSound.beep()
            return
        }
        end(.OK)
    }

    /// 「キャンセル」（Esc）
    @objc func cancel(_ sender: Any?) {
        end(.cancel)
    }

    private func end(_ response: NSApplication.ModalResponse) {
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: response)
        } else {
            onEnd?(response)
        }
    }

    // MARK: - 入力

    func controlTextDidChange(_ notification: Notification) {
        updateTarget()
    }

    /// 欄の文字列を解釈し直し、「移動」の有効・無効を合わせる
    func updateTarget() {
        target = LineJumpTarget.parse(field.stringValue, lineCount: lineCount)
        updateJumpButton()
    }

    private func updateJumpButton() {
        jumpButton.isEnabled = chosenLine != nil
    }
}

/// 行へ移動の文字列（メニューの項目とシート）
enum LineJumpStrings {
    static var menuItem: String {
        String(localized: "Jump to Line…", comment: "Edit > Find menu item that moves the insertion point to a line number")
    }

    static var title: String {
        String(localized: "Jump to Line", comment: "Title of the sheet that asks for a line number to jump to")
    }

    static var fieldLabel: String {
        String(localized: "Line number", comment: "Placeholder and accessibility label of the field in the Jump to Line sheet")
    }

    static func hint(lineCount: Int) -> String {
        String(localized: "Enter a line number from 1 to \(lineCount).", comment: "Explanation below the field in the Jump to Line sheet. The argument is the number of lines in the document")
    }

    static var jump: String {
        String(localized: "Jump", comment: "Default button of the Jump to Line sheet")
    }

    static var cancel: String {
        String(localized: "Cancel", comment: "Button that closes an alert without doing anything")
    }
}
