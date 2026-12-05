import AppKit

/// エディタの上に出すバナーの種類（設計書 8.1）。種類ごとに 1 つまで出す。
///
/// T11 は改行コードの混在で使う。T13 が衝突、「ディスク上にない」、自動保存の失敗を足す。
/// 宣言の順が積む順（上から）になる。
enum EditorBannerKind: Hashable, CaseIterable {
    /// ディスク上で変更された（未保存の変更との衝突。仕様 ED-04）
    case diskConflict
    /// ディスク上にない（削除、外部での移動・名前変更。仕様 ED-04）
    case missingOnDisk
    /// 自動保存できなかった（仕様 ED-08。T13）
    case autosaveFailed
    /// 改行コードが混在している（仕様 ED-05）
    case mixedLineEndings
    /// 差分のタブで、エディタのタブに未保存の変更がある（T43。計画 2 の K8）
    case unsavedChangesInDiff
    /// 進行中の操作（T49。仕様 GIT-09）。文書には積まず、ウィンドウの中央の領域の上に 1 つだけ出す（`OperationBannerViewController`）
    case inProgressOperation

    /// UI テストでバナーを探すための識別子（NFR-09）
    var accessibilityIdentifier: String {
        switch self {
        case .diskConflict: "disk-conflict-banner"
        case .missingOnDisk: "missing-file-banner"
        case .autosaveFailed: "autosave-failure-banner"
        case .mixedLineEndings: "line-ending-banner"
        case .unsavedChangesInDiff: "diff-unsaved-banner"
        case .inProgressOperation: "operation-banner"
        }
    }
}

/// エディタの上のバナー（設計書 8.1）。記号、本文、操作のボタン（0 個以上）、閉じるボタンからなる。
/// 閉じたときの処理（`onClose`）がなければ閉じるボタンを置かない（状態が続く間は出し続けるバナー。T13）。
///
/// 背景は見出しの素材（`NSVisualEffectView` の `.headerView`）と下端の区切り線で、色はセマンティックカラーだけを使う。
/// 「透明度を下げる」「コントラストを上げる」はシステムの素材と色に任せる。
final class EditorBannerView: NSView {
    /// バナーの操作のボタン
    struct Action {
        var title: String
        var handler: @MainActor () -> Void
    }

    enum Style {
        /// 知らせ（改行コードの混在）
        case information
        /// 注意（T13 の衝突、ディスク上にない）
        case warning

        var symbolName: String {
            switch self {
            case .information: "info.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            }
        }

        var tintColor: NSColor {
            switch self {
            case .information: .systemBlue
            case .warning: .systemYellow
            }
        }
    }

    let kind: EditorBannerKind
    /// 本文
    let messageField: NSTextField
    /// 閉じるボタン。閉じられないバナーでは表示に載せない
    let closeButton: NSButton
    /// 操作のボタン（並べた順）
    private(set) var actionButtons: [NSButton] = []
    private var actions: [Action] = []
    private let onClose: (@MainActor (EditorBannerView) -> Void)?

    /// 閉じるボタンがあるか
    var isClosable: Bool {
        onClose != nil
    }

    init(
        kind: EditorBannerKind,
        style: Style,
        message: String,
        actions: [Action] = [],
        onClose: (@MainActor (EditorBannerView) -> Void)?
    ) {
        self.kind = kind
        self.actions = actions
        self.onClose = onClose
        messageField = NSTextField(wrappingLabelWithString: message)
        closeButton = NSButton()
        super.init(frame: .zero)

        let background = NSVisualEffectView()
        background.material = .headerView
        background.blendingMode = .withinWindow
        background.state = .followsWindowActiveState
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        let symbol = NSImageView(image: NSImage(systemSymbolName: style.symbolName, accessibilityDescription: nil) ?? NSImage())
        symbol.contentTintColor = style.tintColor
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(textStyle: .body)
        symbol.setAccessibilityElement(false)
        symbol.setContentHuggingPriority(.required, for: .horizontal)

        messageField.font = .preferredFont(forTextStyle: .body)
        messageField.textColor = .labelColor
        messageField.isSelectable = true
        messageField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for (index, action) in actions.enumerated() {
            let button = NSButton(title: action.title, target: self, action: #selector(performAction(_:)))
            button.tag = index
            button.controlSize = .small
            button.bezelStyle = .push
            button.setContentHuggingPriority(.required, for: .horizontal)
            actionButtons.append(button)
        }

        closeButton.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: String(localized: "Close", comment: "Button that closes a banner above the editor")
        )
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(close(_:))
        closeButton.toolTip = String(localized: "Close", comment: "Button that closes a banner above the editor")
        closeButton.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [symbol, messageField] + actionButtons + (onClose != nil ? [closeButton] : []))
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: separator.topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // VoiceOver では、バナーを 1 つのグループとして本文を読み、ボタンを順にたどる
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(message)
        setAccessibilityIdentifier(kind.accessibilityIdentifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func performAction(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag].handler()
    }

    @objc func close(_ sender: Any?) {
        onClose?(self)
    }
}
