import AppKit
import DiffCore
import WorkspaceKit

// 差分のコメントの行（T71。設計書 8.2 の「コメントの行」。仕様 RV-02、DF-16。計画 3 の M13）

/// 差分ビューに出すコメント。差分のタブが `ReviewComments` から作る。書き始めたばかりのコメントは識別子 0
struct DiffCommentItem: Equatable {
    /// 書き始めたばかりの（まだ下書きにない）コメントの識別子。`ReviewCommentID` は 1 から振るので重ならない
    static let composerID = 0

    var id: Int
    var side: DiffSide
    var lines: ClosedRange<Int>
    var body: String
}

/// 書いている途中の入力。比較を切り替える間、差分のタブが元の比較のものとして預かる
struct DiffCommentInput: Equatable {
    /// 書き始めたばかりのコメント
    var composer: DiffCommentItem?
    /// 書いている状態のコメントの入力（識別子ごと。書き始めたばかりのものを含む）
    var drafts: [Int: String] = [:]

    var isEmpty: Bool { composer == nil && drafts.isEmpty }
}

/// コメントの受け手（差分のタブ）。下書きを足す、直す、消す
@MainActor
protocol DiffCommentDelegate: AnyObject {
    func diffViewDidEditComment(_ controller: DiffViewController)
    /// 下書きを足す。足せなければ false
    func diffView(_ controller: DiffViewController, addCommentOn side: DiffSide, lines: ClosedRange<Int>, body: String) -> Bool
    /// 本文を置き換える。置き換えられなければ false
    func diffView(_ controller: DiffViewController, updateComment id: Int, body: String) -> Bool
    /// 確かめてから消す
    func diffView(_ controller: DiffViewController, deleteComment id: Int)
}

/// コメントの行の文言と大きさ
enum DiffCommentPresentation {
    static let addCommentTitle = String(
        localized: "Add Comment…", comment: "Menu item that starts a review comment on the selected lines of a diff"
    )
    static let editTitle = String(localized: "Edit", comment: "Button of a review comment in a diff that starts editing it")
    static let deleteTitle = String(localized: "Delete…", comment: "Button that deletes a review comment after confirmation")
    static let cancelTitle = String(localized: "Cancel", comment: "Button that closes an alert without doing anything")
    static let saveTitle = String(localized: "Comment", comment: "Button that saves a review comment being written in a diff")
    static let textLabel = String(localized: "Comment", comment: "Accessibility label of the text area of a review comment in a diff")
    static let saveToolTip = String(
        localized: "Save the comment (⌘Return)", comment: "Tooltip of the button that saves a review comment being written in a diff"
    )

    /// 「コメント — 新しい側 12〜14 行目」。行は 0 始まりで受け取る
    static func title(side: DiffSide, lines: ClosedRange<Int>) -> String {
        let place = lineDescription(side: side, lines: lines)
        return String(localized: "Comment — \(place)", comment: "Title of a review comment in a diff. The argument is the side and lines such as New Side, Lines 12–14")
    }

    /// 「新しい側 12〜14 行目」。行は 0 始まりで受け取る
    static func lineDescription(side: DiffSide, lines: ClosedRange<Int>) -> String {
        let first = lines.lowerBound + 1
        let last = lines.upperBound + 1
        switch (side, first == last) {
        case (.old, true):
            return String(localized: "Old Side, Line \(first)", comment: "Place of a review comment on one line of the old side of a diff")
        case (.old, false):
            return String(
                localized: "Old Side, Lines \(first)–\(last)",
                comment: "Place of a review comment on lines of the old side of a diff. The arguments are the first and last line numbers"
            )
        case (.new, true):
            return String(localized: "New Side, Line \(first)", comment: "Place of a review comment on one line of the new side of a diff")
        case (.new, false):
            return String(
                localized: "New Side, Lines \(first)–\(last)",
                comment: "Place of a review comment on lines of the new side of a diff. The arguments are the first and last line numbers"
            )
        }
    }

    /// 行の読み上げ
    static func accessibilityLabel(title: String, body: String) -> String {
        body.isEmpty ? title : String(localized: "\(title): \(body)", comment: "VoiceOver label of a review comment row in a diff. The arguments are the title and the text")
    }

    /// 本文が空白だけか（空白だけのコメントは作らない）
    static func isBlank(_ body: String) -> Bool {
        body.allSatisfy(\.isWhitespace)
    }

    /// 選んだ行から、コメントの側と行を決める。並列表示で最後にクリックした列が左で旧側の行があれば旧側、
    /// そうでなければ新側の行があれば新側、なければ旧側。行はその側の最小から最大まで。内容の行がなければ nil
    static func target(of rows: [DiffRow], layout: DiffLayout, column: DiffColumn?) -> (side: DiffSide, lines: ClosedRange<Int>)? {
        var old: [Int] = []
        var new: [Int] = []
        for row in rows {
            switch row {
            case .context(let oldLine, let newLine):
                old.append(oldLine)
                new.append(newLine)
            case .removed(let line):
                old.append(line)
            case .added(let line):
                new.append(line)
            case .pair(let oldLine, let newLine):
                if let oldLine { old.append(oldLine) }
                if let newLine { new.append(newLine) }
            case .fileHeader, .collapsed, .hunkHeader, .comment:
                break
            }
        }
        let side: DiffSide
        if layout == .sideBySide, column == .left, !old.isEmpty {
            side = .old
        } else if !new.isEmpty {
            side = .new
        } else if !old.isEmpty {
            side = .old
        } else {
            return nil
        }
        let lines = side == .old ? old : new
        guard let first = lines.min(), let last = lines.max() else { return nil }
        return (side, first...last)
    }
}

/// コメントを消す確認。ユニットテストでは画面に出さない偽物に差し替える
@MainActor
protocol ReviewCommentPrompting {
    /// 消すなら true。`window` のシートで出す
    func confirmDeleteComment(on window: NSWindow) async -> Bool
}

/// コメントを消す確認を `NSAlert` のシートで出す。ボタンは「削除」（破壊的な操作）と「キャンセル」（既定。Return）
struct ReviewCommentAlert: ReviewCommentPrompting {
    func confirmDeleteComment(on window: NSWindow) async -> Bool {
        await Self.makeDeleteAlert().beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    static func showSavedExcerpt(_ comment: ReviewComment, on window: NSWindow) {
        makeSavedExcerptAlert(comment).beginSheetModal(for: window)
    }

    static func makeSavedExcerptAlert(_ comment: ReviewComment) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "The saved lines could not be found in this comparison.")
        alert.informativeText = ReviewDraftsPresentation.place(of: comment)
        let text = NSTextView.scrollableTextView()
        text.frame.size = NSSize(width: 360, height: 160)
        if let view = text.documentView as? NSTextView {
            view.isEditable = false
            view.string = [String(localized: "Saved Excerpt"), comment.excerpt.joined(separator: "\n"), comment.body]
                .joined(separator: "\n\n")
        }
        alert.accessoryView = text
        return alert
    }

    /// 1 つ目が「キャンセル」、2 つ目が「削除」
    static func makeDeleteAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Delete this comment?", comment: "Title of the alert that confirms deleting a review comment")
        alert.informativeText = String(localized: "You can’t undo this action.", comment: "Message of an alert that confirms an action that can't be undone")
        let cancel = alert.addButton(withTitle: DiffCommentPresentation.cancelTitle)
        cancel.keyEquivalent = "\r"
        let delete = alert.addButton(withTitle: String(localized: "Delete", comment: "Button that deletes a review comment"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        return alert
    }
}

/// コメントの入力欄。⌘Return で保存する（入力欄が最初の応答者のときだけ）
final class DiffCommentTextView: NSTextView {
    var submitHandler: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if window?.firstResponder === self, flags == .command, event.charactersIgnoringModifiers == "\r" {
            submitHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// コメントの行のセル。題、本文（折り返す）、「編集」「削除…」。書いている間は本文の代わりに入力欄と「キャンセル」「コメント」。
/// 高さは `height(body:editing:width:)` と同じ割り付けで、`layout()` で位置を決める
final class DiffCommentCellView: NSTableCellView, NSTextViewDelegate {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("DiffCommentCell")
    static let accessibilityIdentifierValue = "diff-comment"
    static let textAccessibilityIdentifier = "diff-comment-text"
    static let saveAccessibilityIdentifier = "diff-comment-save"
    static let cancelAccessibilityIdentifier = "diff-comment-cancel"
    static let editAccessibilityIdentifier = "diff-comment-edit"
    static let deleteAccessibilityIdentifier = "diff-comment-delete"

    enum Metrics {
        /// 行の端から枠まで
        static let outer = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        /// 枠の内側の余白
        static let padding: CGFloat = 8
        static let titleRowHeight: CGFloat = 20
        static let spacing: CGFloat = 6
        static let editorHeight: CGFloat = 84
        static let buttonRowHeight: CGFloat = 24
    }

    let titleLabel = NSTextField(labelWithString: "")
    let bodyLabel = NSTextField(wrappingLabelWithString: "")
    let editButton = NSButton(title: DiffCommentPresentation.editTitle, target: nil, action: nil)
    let deleteButton = NSButton(title: DiffCommentPresentation.deleteTitle, target: nil, action: nil)
    let textScrollView = NSScrollView()
    let textView = DiffCommentTextView(frame: .zero)
    let cancelButton = NSButton(title: DiffCommentPresentation.cancelTitle, target: nil, action: nil)
    let saveButton = NSButton(title: DiffCommentPresentation.saveTitle, target: nil, action: nil)

    /// 書いている状態か
    private(set) var isEditing = false
    var editHandler: (() -> Void)?
    var deleteHandler: (() -> Void)?
    var cancelHandler: (() -> Void)?
    var saveHandler: (() -> Void)?
    /// 入力欄の文字が変わった
    var textChangeHandler: ((String) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityElement(false)
        bodyLabel.font = Self.bodyFont
        bodyLabel.isSelectable = true
        textField = titleLabel

        for (button, identifier, action) in [
            (editButton, Self.editAccessibilityIdentifier, #selector(editPressed(_:))),
            (deleteButton, Self.deleteAccessibilityIdentifier, #selector(deletePressed(_:))),
        ] {
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .preferredFont(forTextStyle: .subheadline)
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(identifier)
        }
        for (button, identifier, action) in [
            (cancelButton, Self.cancelAccessibilityIdentifier, #selector(cancelPressed(_:))),
            (saveButton, Self.saveAccessibilityIdentifier, #selector(savePressed(_:))),
        ] {
            button.bezelStyle = .push
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier(identifier)
        }
        saveButton.toolTip = DiffCommentPresentation.saveToolTip

        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = Self.bodyFont
        textView.textColor = .textColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = self
        textView.setAccessibilityLabel(DiffCommentPresentation.textLabel)
        textView.setAccessibilityIdentifier(Self.textAccessibilityIdentifier)
        textView.submitHandler = { [weak self] in self?.saveHandler?() }
        textScrollView.documentView = textView
        textScrollView.hasVerticalScroller = true
        textScrollView.autohidesScrollers = true
        textScrollView.borderType = .bezelBorder

        for view in [titleLabel, bodyLabel, editButton, deleteButton, textScrollView, cancelButton, saveButton] as [NSView] {
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    static var bodyFont: NSFont { .preferredFont(forTextStyle: .body) }

    /// - Parameters:
    ///   - editingText: 書いている状態なら入力欄の文字。nil なら本文を出す
    func configure(title: String, body: String, editingText: String?) {
        titleLabel.stringValue = title
        bodyLabel.stringValue = body
        isEditing = editingText != nil
        if let editingText, textView.string != editingText {
            textView.string = editingText
            textView.undoManager?.removeAllActions(withTarget: textView.textStorage as Any)
        }
        bodyLabel.isHidden = isEditing
        editButton.isHidden = isEditing
        deleteButton.isHidden = isEditing
        textScrollView.isHidden = !isEditing
        cancelButton.isHidden = !isEditing
        saveButton.isHidden = !isEditing
        updateSaveButton()
        setAccessibilityLabel(DiffCommentPresentation.accessibilityLabel(title: title, body: isEditing ? "" : body))
        needsLayout = true
        needsDisplay = true
    }

    private func updateSaveButton() {
        saveButton.isEnabled = !DiffCommentPresentation.isBlank(textView.string)
    }

    // MARK: - 大きさ

    /// 本文の欄の幅
    static func contentWidth(inRowWidth width: CGFloat) -> CGFloat {
        max(width - Metrics.outer.left - Metrics.outer.right - Metrics.padding * 2, 40)
    }

    private static let sizingLabel: NSTextField = {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = bodyFont
        return label
    }()

    /// 本文の高さ（折り返した高さ）
    static func bodyHeight(_ body: String, width: CGFloat) -> CGFloat {
        sizingLabel.font = bodyFont
        sizingLabel.stringValue = body.isEmpty ? " " : body
        let size = sizingLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)) ?? .zero
        return ceil(size.height)
    }

    /// 行の高さ
    static func height(body: String, editing: Bool, width: CGFloat) -> CGFloat {
        let frame = Metrics.outer.top + Metrics.outer.bottom + Metrics.padding * 2 + Metrics.titleRowHeight + Metrics.spacing
        if editing {
            return frame + Metrics.editorHeight + Metrics.spacing + Metrics.buttonRowHeight
        }
        return frame + bodyHeight(body, width: contentWidth(inRowWidth: width))
    }

    /// 枠
    private var boxRect: NSRect {
        NSRect(
            x: Metrics.outer.left, y: Metrics.outer.top,
            width: max(bounds.width - Metrics.outer.left - Metrics.outer.right, 0),
            height: max(bounds.height - Metrics.outer.top - Metrics.outer.bottom, 0)
        )
    }

    override func layout() {
        super.layout()
        let content = boxRect.insetBy(dx: Metrics.padding, dy: Metrics.padding)
        var trailing = content.maxX
        if !isEditing {
            for button in [deleteButton, editButton] {
                let size = button.fittingSize
                trailing -= size.width
                button.frame = NSRect(x: trailing, y: content.minY + (Metrics.titleRowHeight - size.height) / 2, width: size.width, height: size.height)
                trailing -= 4
            }
        }
        let titleHeight = titleLabel.fittingSize.height
        titleLabel.frame = NSRect(
            x: content.minX, y: content.minY + (Metrics.titleRowHeight - titleHeight) / 2,
            width: max(trailing - content.minX - 4, 0), height: titleHeight
        )
        let top = content.minY + Metrics.titleRowHeight + Metrics.spacing
        if isEditing {
            textScrollView.frame = NSRect(x: content.minX, y: top, width: content.width, height: Metrics.editorHeight)
            var x = content.maxX
            let buttonsTop = top + Metrics.editorHeight + Metrics.spacing
            for button in [saveButton, cancelButton] {
                let size = button.fittingSize
                x -= size.width
                button.frame = NSRect(x: x, y: buttonsTop + (Metrics.buttonRowHeight - size.height) / 2, width: size.width, height: size.height)
                x -= 8
            }
        } else {
            bodyLabel.preferredMaxLayoutWidth = content.width
            bodyLabel.frame = NSRect(x: content.minX, y: top, width: content.width, height: max(content.maxY - top, 0))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: boxRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    // MARK: - 操作

    @objc private func editPressed(_ sender: NSButton) {
        editHandler?()
    }

    @objc private func deletePressed(_ sender: NSButton) {
        deleteHandler?()
    }

    @objc private func cancelPressed(_ sender: NSButton) {
        cancelHandler?()
    }

    @objc private func savePressed(_ sender: NSButton) {
        saveHandler?()
    }

    func textDidChange(_ notification: Notification) {
        updateSaveButton()
        textChangeHandler?(textView.string)
    }

    /// ⎋ で取りやめる
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelHandler?()
            return true
        }
        return false
    }
}
