import AppKit

/// ファイルツリーのキーボードのコマンド（仕様 FT-06、設計書 2.5）。
///
/// Return と ⌘⌫ はテキスト編集のキーなので、メインメニューのキー等価にせず、ツリーのキー入力として受ける（設計書 2.1）
enum FileTreeKeyCommand: Equatable {
    /// Space: Quick Look の開閉
    case toggleQuickLook
    /// ⌘↓: 固定のタブで開く（Finder の「開く」と同じキー）
    case openInTab
    /// Return: 名前の編集を始める（Finder と同じキー。T14）
    case rename
    /// ⌘⌫: ゴミ箱に入れる（Finder と同じキー。T14）
    case moveToTrash

    /// キーの押下に当たるコマンド。なければ nil（アウトラインの標準の処理に任せる）
    init?(keyDown event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.charactersIgnoringModifiers == " ", modifiers.isEmpty {
            self = .toggleQuickLook
        } else if event.specialKey == .downArrow, modifiers == .command {
            self = .openInTab
        } else if event.specialKey == .carriageReturn || event.specialKey == .enter, modifiers.isEmpty {
            self = .rename
        } else if event.specialKey == .delete, modifiers == .command {
            self = .moveToTrash
        } else {
            return nil
        }
    }
}

/// `FileTreeOutlineView` のキー入力を受ける相手（`FileNavigatorViewController`）
@MainActor
protocol FileTreeOutlineViewKeyHandling: AnyObject {
    /// ツリーのコマンドのキーを処理する
    func fileTreeOutlineView(_ outlineView: FileTreeOutlineView, perform command: FileTreeKeyCommand)
}

/// ファイルツリーのアウトライン（設計書 2.5）。標準の `NSOutlineView` に、次だけを足す。
///
/// - Space、⌘↓、Return、⌘⌫ を、標準の処理（タイプして選択、末尾への移動）より先にツリーのコマンドにする
/// - 標準のキー処理の最中かどうか（`keyEventInProgress`）を示す。選択の変化がキーボードによるものかを見分けるのに使う
/// - 行のない場所では、行のメニューの代わりに `backgroundMenu`（新規ファイル、新規フォルダ。T14）を出す
final class FileTreeOutlineView: NSOutlineView {
    weak var keyHandler: (any FileTreeOutlineViewKeyHandling)?
    /// 行のない場所のコンテキストメニュー
    var backgroundMenu: NSMenu?

    /// 標準のキー処理の最中なら、そのキーの押下
    private(set) var keyEventInProgress: NSEvent?

    override func keyDown(with event: NSEvent) {
        if let command = FileTreeKeyCommand(keyDown: event), let keyHandler {
            keyHandler.fileTreeOutlineView(self, perform: command)
            return
        }
        let previous = keyEventInProgress
        keyEventInProgress = event
        defer { keyEventInProgress = previous }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard row(at: point) >= 0 else { return backgroundMenu }
        return super.menu(for: event)
    }
}

/// ファイルツリーの 1 行のセル（アイコン、名前、Git の状態の文字）。標準の `NSTableCellView` の構成で、独自の描画はしない。
///
/// 名前の文字の大きさはアウトラインの `rowSizeStyle`（システム設定のサイドバーのアイコンの大きさ）に AppKit が合わせる。
/// アイコンの大きさは、ここで行の大きさに合わせる。
final class FileTreeCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FileTreeCell")

    private let iconView = NSImageView()
    /// 名前の欄。ふだんはラベルで、名前の編集の間だけ編集できる（T14）
    let nameField = NSTextField(labelWithString: "")
    /// Git の状態の文字（T41。設計 2.5）。読み上げは名前の要素の値にまとめる
    private let statusField = NSTextField(labelWithString: "")
    /// 表示中の Git の状態
    private(set) var gitDecoration = FileTreeGitDecoration.none
    private var iconSizeConstraints: [NSLayoutConstraint] = []
    /// 名前の編集の間だけ、欄を行の右端まで広げる
    private var editingWidthConstraint: NSLayoutConstraint?
    /// 名前を編集しているか
    private(set) var isEditingName = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        // VoiceOver では名前だけを読む。アイコンは種類の見た目で、読み上げの情報を足さない
        iconView.setAccessibilityElement(false)
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.cell?.truncatesLastVisibleLine = true
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusField.translatesAutoresizingMaskIntoConstraints = false
        statusField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        statusField.alignment = .center
        statusField.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusField.setContentHuggingPriority(.required, for: .horizontal)
        statusField.setAccessibilityElement(false)
        addSubview(iconView)
        addSubview(nameField)
        addSubview(statusField)
        imageView = iconView
        textField = nameField

        iconSizeConstraints = [
            iconView.widthAnchor.constraint(equalToConstant: Self.iconSize(for: rowSizeStyle)),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconSize(for: rowSizeStyle)),
        ]
        NSLayoutConstraint.activate(iconSizeConstraints + [
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            statusField.firstBaselineAnchor.constraint(equalTo: nameField.firstBaselineAnchor),
            // 名前の編集の間は、編集欄を行の右端まで広げる（必須の制約が勝つ）
            {
                let spacing = nameField.trailingAnchor.constraint(lessThanOrEqualTo: statusField.leadingAnchor, constant: -4)
                spacing.priority = .defaultHigh
                return spacing
            }(),
        ])
        editingWidthConstraint = nameField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var rowSizeStyle: NSTableView.RowSizeStyle {
        didSet {
            let size = Self.iconSize(for: rowSizeStyle)
            iconSizeConstraints.forEach { $0.constant = size }
        }
    }

    /// 行の大きさに合わせたアイコンの大きさ（ポイント）
    static func iconSize(for style: NSTableView.RowSizeStyle) -> CGFloat {
        switch style {
        case .small: 16
        case .large: 24
        default: 18
        }
    }

    /// 項目を表示する。`identifier` は UI テストが行を引くための相対パス（NFR-09）
    func configure(name: String, icon: NSImage, identifier: String, git: FileTreeGitDecoration = .none) {
        if isEditingName {
            endEditingName(displaying: name)
        }
        nameField.stringValue = name
        iconView.image = icon
        // 表の行とセルのビューに付けた識別子はアクセシビリティに出ない。名前の文字の要素（テキストフィールドのセル）は
        // そのまま出るので、そこに付ける（設計書 2.5）
        nameField.cell?.setAccessibilityIdentifier(identifier)
        gitDecoration = git
        applyGitDecoration()
    }

    /// Git の状態だけを変える（行を作り直さない。T41）
    func updateGitDecoration(_ decoration: FileTreeGitDecoration) {
        guard decoration != gitDecoration else { return }
        gitDecoration = decoration
        applyGitDecoration()
    }

    /// 状態の文字、色、読み上げを当てる。選択した行（強調の背景）では標準の色に戻す
    private func applyGitDecoration() {
        statusField.stringValue = gitDecoration.badge ?? ""
        statusField.isHidden = gitDecoration.badge == nil || isEditingName
        applyGitColors()
        guard !isEditingName else { return }
        // 状態があるときだけ、名前をラベルに、状態を値にする。ないときは名前の文字を値にする。
        // 一度 `setAccessibilityValue(_:)` で値を当てたセルは、nil を当てても名前の文字に戻らず値がなくなる
        // （`accessibilityValue()` が nil を返す）ので、名前を明示する
        if let value = gitDecoration.accessibilityValue {
            nameField.cell?.setAccessibilityLabel(nameField.stringValue)
            nameField.cell?.setAccessibilityValue(value)
        } else {
            nameField.cell?.setAccessibilityLabel(nil)
            nameField.cell?.setAccessibilityValue(nameField.stringValue)
        }
    }

    private func applyGitColors() {
        guard !isEditingName else { return }
        if backgroundStyle == .emphasized {
            nameField.textColor = .labelColor
            statusField.textColor = .labelColor
            return
        }
        nameField.textColor = gitDecoration.dimsName ? .secondaryLabelColor : (gitDecoration.tint ?? .labelColor)
        statusField.textColor = gitDecoration.tint ?? .secondaryLabelColor
    }

    // MARK: - 名前の編集（T14。設計書 2.5）

    /// 名前の欄を編集できるようにして最初の応答者にし、`selection`（UTF-16）を選ぶ。最初の応答者にできなければ false
    func beginEditingName(_ text: String, selecting selection: NSRange, delegate: any NSTextFieldDelegate) -> Bool {
        guard let window else { return false }
        isEditingName = true
        nameField.stringValue = text
        nameField.isEditable = true
        nameField.isSelectable = true
        nameField.drawsBackground = true
        nameField.backgroundColor = .textBackgroundColor
        nameField.textColor = .textColor
        nameField.focusRingType = .exterior
        nameField.usesSingleLineMode = true
        nameField.lineBreakMode = .byClipping
        nameField.cell?.isScrollable = true
        nameField.cell?.backgroundStyle = .normal
        nameField.delegate = delegate
        // 識別子は付けたまま、VoiceOver には編集欄の名前を読ませる
        nameField.cell?.setAccessibilityLabel(FileOperationStrings.nameFieldLabel)
        nameField.cell?.setAccessibilityValue(nil)
        statusField.isHidden = true
        editingWidthConstraint?.isActive = true
        guard window.makeFirstResponder(nameField) else {
            endEditingName(displaying: text)
            return false
        }
        nameField.currentEditor()?.selectedRange = selection
        return true
    }

    /// 編集中の文字列（欄が編集中なら編集欄の中身）
    var editedName: String {
        nameField.currentEditor()?.string ?? nameField.stringValue
    }

    /// 名前の欄が今、編集欄を持っているか（最初の応答者か）
    var hasFieldEditor: Bool {
        nameField.currentEditor() != nil
    }

    /// 名前の編集をやめて、ラベルに戻す。`name` を表示する
    func endEditingName(displaying name: String) {
        isEditingName = false
        nameField.abortEditing()
        nameField.delegate = nil
        nameField.isEditable = false
        nameField.isSelectable = false
        nameField.drawsBackground = false
        nameField.textColor = .labelColor
        nameField.focusRingType = .default
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.cell?.isScrollable = false
        nameField.cell?.truncatesLastVisibleLine = true
        nameField.cell?.backgroundStyle = backgroundStyle
        nameField.cell?.setAccessibilityLabel(nil)
        editingWidthConstraint?.isActive = false
        nameField.stringValue = name
        applyGitDecoration()
    }

    /// 選択した行の強調（白い文字）を、編集の間は名前の欄に当てない（白い背景に白い文字にしない）
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if isEditingName {
                nameField.cell?.backgroundStyle = .normal
            }
            applyGitColors()
        }
    }
}
