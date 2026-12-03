import AppKit

/// ファイルツリーのキーボードのコマンド（仕様 FT-06、設計書 2.5）。Return（名前変更）は T14 で足す。
enum FileTreeKeyCommand: Equatable {
    /// Space: Quick Look の開閉
    case toggleQuickLook
    /// ⌘↓: 固定のタブで開く（Finder の「開く」と同じキー）
    case openInTab

    /// キーの押下に当たるコマンド。なければ nil（アウトラインの標準の処理に任せる）
    init?(keyDown event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.charactersIgnoringModifiers == " ", modifiers.isEmpty {
            self = .toggleQuickLook
        } else if event.specialKey == .downArrow, modifiers == .command {
            self = .openInTab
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
/// - Space と ⌘↓ を、標準の処理（タイプして選択、末尾への移動）より先にツリーのコマンドにする
/// - 標準のキー処理の最中かどうか（`keyEventInProgress`）を示す。選択の変化がキーボードによるものかを見分けるのに使う
/// - 行のない場所ではコンテキストメニューを出さない
final class FileTreeOutlineView: NSOutlineView {
    weak var keyHandler: (any FileTreeOutlineViewKeyHandling)?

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
        guard row(at: point) >= 0 else { return nil }
        return super.menu(for: event)
    }
}

/// ファイルツリーの 1 行のセル（アイコンと名前）。標準の `NSTableCellView` の構成で、独自の描画はしない。
///
/// 名前の文字の大きさはアウトラインの `rowSizeStyle`（システム設定のサイドバーのアイコンの大きさ）に AppKit が合わせる。
/// アイコンの大きさは、ここで行の大きさに合わせる。
final class FileTreeCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FileTreeCell")

    private let iconView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private var iconSizeConstraints: [NSLayoutConstraint] = []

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
        addSubview(iconView)
        addSubview(nameField)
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
        ])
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
    func configure(name: String, icon: NSImage, identifier: String) {
        nameField.stringValue = name
        iconView.image = icon
        // 表の行とセルのビューに付けた識別子はアクセシビリティに出ない。名前の文字の要素（テキストフィールドのセル）は
        // そのまま出るので、そこに付ける（設計書 2.5）
        nameField.cell?.setAccessibilityIdentifier(identifier)
    }
}
