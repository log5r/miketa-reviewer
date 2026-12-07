import AppKit
import GitKit
import WorkspaceKit

/// 「ソース管理」のメニューと「変更」ナビゲータのコンテキストメニューの項目名（T40。設計書 2.3）
enum SourceControlStrings {
    static var menuTitle: String {
        String(localized: "Source Control", comment: "Menu title of the menu with Git commands")
    }

    static var commit: String {
        String(localized: "Commit…", comment: "Source Control menu item that shows the Changes navigator and moves the focus to the commit message")
    }

    static var stage: String {
        String(localized: "Stage", comment: "Source Control menu and Changes navigator context menu item that stages the selected files")
    }

    static var unstage: String {
        String(localized: "Unstage", comment: "Source Control menu and Changes navigator context menu item that unstages the selected files")
    }

    static var discard: String {
        String(localized: "Discard Changes…", comment: "Source Control menu and Changes navigator context menu item that discards unstaged changes after confirmation")
    }

    static var createRepository: String {
        String(localized: "Create Git Repository", comment: "Source Control menu item and Changes navigator button that runs git init in the folder")
    }

    static var trustFolder: String {
        String(localized: "Trust Folder…", comment: "Button in the Changes navigator in Restricted Mode that asks to trust the folder")
    }

    static var navigatorsMenu: String {
        String(localized: "Navigators", comment: "View menu item that opens the submenu for choosing the navigator")
    }
}

/// 「変更」ナビゲータの確認と知らせ（テストで差し替える）
protocol ChangesPrompting {
    /// 破棄の確認。「変更を破棄」を選んだら true
    func confirmDiscard(_ confirmation: ChangesPresentation.DiscardConfirmation, on window: NSWindow) async -> Bool
    /// 知らせるだけのシート
    func inform(_ notice: ChangesPresentation.DiscardConfirmation, on window: NSWindow) async
}

/// 確認をウィンドウのシート（`NSAlert`）で出す。「キャンセル」が既定（Return）、「変更を破棄」は破壊的な操作で既定にしない（NFR-06）
struct ChangesAlert: ChangesPrompting {
    /// UI テストでボタンを探すための識別子（NFR-09）
    enum ButtonIdentifier {
        static let cancel = "discard-changes-cancel"
        static let discard = "discard-changes-discard"
    }

    func confirmDiscard(_ confirmation: ChangesPresentation.DiscardConfirmation, on window: NSWindow) async -> Bool {
        await Self.makeDiscardAlert(confirmation).beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    func inform(_ notice: ChangesPresentation.DiscardConfirmation, on window: NSWindow) async {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = notice.message
        alert.informativeText = notice.informativeText
        _ = await alert.beginSheetModal(for: window)
    }

    static func makeDiscardAlert(_ confirmation: ChangesPresentation.DiscardConfirmation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = confirmation.message
        alert.informativeText = confirmation.informativeText
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes an alert without doing anything"))
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\r"
        let discard = alert.addButton(withTitle: ChangesPresentation.discardButtonTitle)
        discard.setAccessibilityIdentifier(ButtonIdentifier.discard)
        discard.keyEquivalent = ""
        discard.hasDestructiveAction = true
        return alert
    }
}

/// 一覧の代わりに出す表示（題、説明、ボタン、進捗）
final class ChangesPlaceholderView: NSStackView {
    let titleLabel = NSTextField(labelWithString: "")
    let messageLabel = NSTextField(wrappingLabelWithString: "")
    let progress = NSProgressIndicator()
    let button = NSButton(title: "", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .centerX
        spacing = 8
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.textColor = .secondaryLabelColor
        messageLabel.font = .preferredFont(forTextStyle: .subheadline)
        messageLabel.alignment = .center
        messageLabel.textColor = .secondaryLabelColor
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        button.bezelStyle = .push
        button.controlSize = .regular
        for view in [progress, titleLabel, messageLabel, button] as [NSView] {
            addArrangedSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(_ placeholder: ChangesPresentation.Placeholder) {
        titleLabel.stringValue = placeholder.title
        messageLabel.stringValue = placeholder.message ?? ""
        messageLabel.isHidden = placeholder.message == nil
        if placeholder.showsProgress {
            progress.startAnimation(nil)
        } else {
            progress.stopAnimation(nil)
        }
        switch placeholder.button {
        case .trust?:
            button.title = SourceControlStrings.trustFolder
            button.setAccessibilityIdentifier(ChangesNavigatorViewController.trustButtonAccessibilityIdentifier)
            button.isHidden = false
        case .createRepository?:
            button.title = SourceControlStrings.createRepository
            button.setAccessibilityIdentifier(ChangesNavigatorViewController.createRepositoryButtonAccessibilityIdentifier)
            button.isHidden = false
        case nil:
            button.isHidden = true
        }
        setAccessibilityLabel([placeholder.title, placeholder.message].compactMap(\.self).joined(separator: "\n"))
    }
}

/// グループの行（「未ステージ」と件数）
final class ChangeGroupCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("ChangeGroupCell")
    private let titleField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        titleField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleField)
        textField = titleField
        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(title: String, count: Int) {
        titleField.stringValue = "\(title) (\(count))"
        setAccessibilityLabel(String(localized: "\(title), \(count) files", comment: "Accessibility label of a group in the Changes navigator. The arguments are the group name and the number of files"))
    }
}

/// ファイルの行（アイコン、ファイル名、親のフォルダ、状態の文字）。状態は文字でも示し、色に頼らない（NFR-09）
final class ChangeCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("ChangeCell")
    private let iconView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let folderField = NSTextField(labelWithString: "")
    private let statusField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)
        folderField.lineBreakMode = .byTruncatingHead
        folderField.textColor = .secondaryLabelColor
        folderField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        statusField.textColor = .secondaryLabelColor
        statusField.alignment = .center
        statusField.setContentCompressionResistancePriority(.required, for: .horizontal)
        // 読み上げは行のラベル（ファイル名、状態、グループ）にまとめる
        for field in [nameField, folderField, statusField] {
            field.setAccessibilityElement(false)
        }
        let size = FileTreeCellView.iconSize(for: .default)
        for view in [iconView, nameField, folderField, statusField] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        imageView = iconView
        textField = nameField
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: size),
            iconView.heightAnchor.constraint(equalToConstant: size),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            folderField.leadingAnchor.constraint(equalTo: nameField.trailingAnchor, constant: 6),
            folderField.firstBaselineAnchor.constraint(equalTo: nameField.firstBaselineAnchor),
            statusField.leadingAnchor.constraint(greaterThanOrEqualTo: folderField.trailingAnchor, constant: 6),
            statusField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            statusField.firstBaselineAnchor.constraint(equalTo: nameField.firstBaselineAnchor),
            statusField.widthAnchor.constraint(greaterThanOrEqualToConstant: 14),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        folderField.isHidden = folderField.frame.width < folderField.intrinsicContentSize.width
    }

    func configure(_ item: ChangeItem, icon: NSImage) {
        iconView.image = icon
        nameField.stringValue = ChangesPresentation.fileName(of: item.path)
        folderField.stringValue = ChangesPresentation.folder(of: item.path)
        statusField.stringValue = ChangesPresentation.letter(of: item.kind)
        needsLayout = true
        // 削除は名前に取り消し線を引かず、状態の文字（D）と読み上げで示す（色や装飾だけに頼らない）
        toolTip = ChangesPresentation.toolTip(of: item)
        setAccessibilityLabel(ChangesPresentation.accessibilityLabel(of: item))
        setAccessibilityIdentifier("change-\(item.group)-\(item.path.string)")
    }
}
