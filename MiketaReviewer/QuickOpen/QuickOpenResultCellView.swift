import AppKit
import WorkspaceKit

/// クイックオープンの文字列（NFR-10）
enum QuickOpenStrings {
    /// メニューの項目
    static var menuTitle: String {
        String(localized: "Open Quickly…", comment: "File menu item that shows the panel to open a file by typing part of its name")
    }

    /// パネルの名前（VoiceOver が読む）
    static var panelTitle: String {
        String(localized: "Open Quickly", comment: "Accessibility title of the panel to open a file by typing part of its name")
    }

    static var placeholder: String {
        String(localized: "Search files by name", comment: "Placeholder of the search field in the Open Quickly panel")
    }

    static var resultsLabel: String {
        String(localized: "Matching Files", comment: "Accessibility label of the list of files in the Open Quickly panel")
    }

    static var noMatches: String {
        String(localized: "No Matches", comment: "Shown in the Open Quickly panel when no file matches what was typed")
    }

    static var indexing: String {
        String(localized: "Indexing files…", comment: "Tooltip and accessibility label of the progress indicator in the Open Quickly panel while the list of files is being built")
    }

    /// 候補の行の読み上げ（名前と、親のフォルダの相対パス）
    static func resultLabel(name: String, directory: String) -> String {
        guard !directory.isEmpty else { return name }
        return String(
            localized: "\(name), \(directory)",
            comment: "Accessibility label of a file in the Open Quickly panel. The arguments are the file name and the path of its folder"
        )
    }
}

/// 候補の行の背景。検索フィールドにフォーカスがあっても、選択を強調の色で描く（Xcode の Open Quickly と同じ）
final class QuickOpenRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }
}

/// 候補の 1 行（アイコン、名前、親のフォルダのパス）。一致した文字は太字にする（色だけに頼らない。NFR-09）
final class QuickOpenResultCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("QuickOpenResultCell")
    static let rowHeight: CGFloat = 40

    private let nameField = NSTextField(labelWithString: "")
    private let pathField = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: Self.rowHeight))
        identifier = Self.identifier
        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        imageView = icon
        addSubview(icon)

        for field in [nameField, pathField] {
            field.lineBreakMode = .byTruncatingMiddle
            field.maximumNumberOfLines = 1
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(field)
        }
        textField = nameField
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            nameField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            nameField.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            pathField.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            pathField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            pathField.topAnchor.constraint(equalTo: centerYAnchor, constant: 1),
        ])
        // 行を 1 つの要素として読ませる（名前とパス）
        nameField.setAccessibilityElement(false)
        pathField.setAccessibilityElement(false)
        icon.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 候補を表示する
    func configure(with match: FileNameMatch, icon: NSImage) {
        imageView?.image = icon
        nameField.attributedStringValue = Self.highlighted(
            match.name, ranges: match.nameHighlights, size: NSFont.systemFontSize, color: .labelColor
        )
        pathField.attributedStringValue = Self.highlighted(
            match.directory, ranges: match.directoryHighlights, size: NSFont.smallSystemFontSize, color: .secondaryLabelColor
        )
        pathField.isHidden = match.directory.isEmpty
        setAccessibilityLabel(QuickOpenStrings.resultLabel(name: match.name, directory: match.directory))
    }

    /// 表示している名前（テスト用）
    var displayedName: NSAttributedString { nameField.attributedStringValue }
    /// 表示しているパス（テスト用）
    var displayedPath: NSAttributedString { pathField.attributedStringValue }

    /// `ranges`（UTF-16 の位置）を太字にした文字列。範囲が文字列の外に出ていれば、その範囲は使わない
    static func highlighted(_ text: String, ranges: [Range<Int>], size: CGFloat, color: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
        let length = result.length
        let bold = NSFont.systemFont(ofSize: size, weight: .bold)
        for range in ranges where range.lowerBound >= 0 && range.upperBound <= length {
            result.addAttribute(.font, value: bold, range: NSRange(location: range.lowerBound, length: range.count))
        }
        return result
    }
}
