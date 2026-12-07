import AppKit
import WorkspaceKit

/// 同名の別ファイルだけに、区別がつくまで親フォルダ名を添える。
enum FileDisplayNames {
    static func names(for paths: [String]) -> [String: String] {
        var names: [String: String] = [:]
        let groups = Dictionary(grouping: Set(paths), by: { $0.split(separator: "/").last })
        for group in groups.values {
            for path in group {
                let parts = path.split(separator: "/")
                var count = 1
                var name = parts.suffix(count).joined(separator: "/")
                while count < parts.count && group.contains(where: { $0 != path && ($0 == name || $0.hasSuffix("/" + name)) }) {
                    count += 1
                    name = parts.suffix(count).joined(separator: "/")
                }
                names[path] = name
            }
        }
        return names
    }
}

/// タブバーに出す 1 つのタブの内容
struct EditorTabBarItem: Equatable {
    /// タブの同一性（文書の同一性）
    var id: ObjectIdentifier
    /// ファイル名
    var name: String
    /// 相対パス（ツールチップと、UI テストの識別子）。ワークスペースの外の差分のタブ（T55）ではリポジトリのパス
    var relativePath: String
    /// プレビュータブか（名前を斜体にする。仕様 ED-10）
    var isPreview: Bool
    /// 未保存の変更があるか（閉じるボタンの位置に点を出す。T12）
    var isEdited = false
    /// ディスク上にないか（名前に取り消し線を引く。T13、仕様 ED-04）
    var isMissingOnDisk = false
    /// 差分のタブか（T43。アイコンを差分の記号にし、読み上げに「差分」を添える）。ディスクとの比較のタブも含む
    var isDiff = false
    /// ディスクとの比較のタブか（T51。読み上げに「ディスクとの比較」を添え、識別子を分ける）
    var isDiskComparison = false
    /// 編集の提案のタブか（T68。読み上げに「編集の提案」を添え、識別子を分ける）
    var isProposal = false
    /// ワークスペースの外の差分のタブか（T55。ツールチップと読み上げに「ワークスペースの外」を添え、識別子を分ける）
    var isOutsideWorkspace = false
    /// ターンの差分のタブの範囲（T70。読み上げに「ターンでの変更」などを添え、識別子を分ける）。ほかのタブは nil
    var turnChangeScope: TurnChangeTarget.Scope?

    /// ツールチップとアクセシビリティのヘルプ。ワークスペースの外なら、そのことを添える（T55）
    var helpText: String {
        isOutsideWorkspace ? DiffTabPresentation.outsideWorkspaceHelp(path: relativePath) : relativePath
    }
}

/// 中央のタブバー（設計書 2.3）。Xcode に倣った軽いビュー。
///
/// - 背景は見出しの素材（`NSVisualEffectView` の `.headerView`）と下端の区切り線。色はセマンティックカラーだけを使い、
///   「透明度を下げる」「コントラストを上げる」はシステムの素材と色に任せる
/// - タブの幅はバーの幅を等分し、最小幅を下回るときは最小幅で並べて横にスクロールする（スクローラーは出さない）
/// - クリックで選び、ダブルクリックで固定にする。どちらもモデルに伝えるだけで、表示は `update(items:selectedID:)` で変わる
/// - 左端の閉じるボタン（ポインタが乗っている間だけ見える）と未保存の点（T12）。閉じるのは `onClose` で伝えるだけ
/// - アクセシビリティ: バーは `tabGroup`、タブは `radioButton`（値は選択中なら 1、役割の説明は「タブ」か「プレビュータブ」）。
///   未保存のタブはラベルに「編集済み」を添え、閉じるのはカスタムアクション「タブを閉じる」で行う
final class EditorTabBarView: NSView {
    static let accessibilityIdentifierValue = "editor-tab-bar"
    /// タブの識別子の接頭辞。続けて相対パスを付ける（NFR-09）
    static let tabAccessibilityIdentifierPrefix = "editor-tab:"
    /// 差分のタブの識別子の接頭辞（T43）。同じパスのエディタのタブと区別する
    static let diffTabAccessibilityIdentifierPrefix = "editor-diff-tab:"
    /// ディスクとの比較のタブの識別子の接頭辞（T51）
    static let diskComparisonTabAccessibilityIdentifierPrefix = "editor-disk-comparison-tab:"
    static let proposalTabAccessibilityIdentifierPrefix = "editor-proposal-tab:"
    static let turnChangeTabAccessibilityIdentifierPrefix = "editor-turn-tab:"
    /// ワークスペースの外の差分のタブの識別子の接頭辞（T55）。後ろはリポジトリのパス
    static let outsideDiffTabAccessibilityIdentifierPrefix = "editor-outside-diff-tab:"

    /// 差分のタブのアイコン
    static var diffIcon: NSImage {
        NSImage(systemSymbolName: "plus.forwardslash.minus", accessibilityDescription: nil) ?? NSImage()
    }
    /// バーの高さ
    static let height: CGFloat = 30
    /// タブの最小幅
    static let minimumTabWidth: CGFloat = 120

    /// タブをクリックした（選ぶ）
    var onSelect: (@MainActor (ObjectIdentifier) -> Void)?
    /// タブをダブルクリックした（固定にする）
    var onPin: (@MainActor (ObjectIdentifier) -> Void)?
    /// タブの閉じるボタンを押した（閉じる流れに渡す。T12）
    var onClose: (@MainActor (ObjectIdentifier) -> Void)?

    /// 並べているタブ（左から）
    private(set) var tabViews: [EditorTabItemView] = []
    private(set) var selectedID: ObjectIdentifier?
    let scrollView = NSScrollView()
    private let tabContainer = FlippedView()
    private let iconProvider: FileTreeIconProvider

    init(iconProvider: FileTreeIconProvider) {
        self.iconProvider = iconProvider
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: Self.height))

        let background = NSVisualEffectView()
        background.material = .headerView
        background.blendingMode = .withinWindow
        background.state = .followsWindowActiveState
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)

        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = tabContainer
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.setAccessibilityElement(false)
        addSubview(scrollView)

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: separator.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - 内容

    /// タブの並びと選択を写す。同じ同一性のタブのビューは使い回す
    func update(items: [EditorTabBarItem], selectedID: ObjectIdentifier?) {
        var existing = Dictionary(uniqueKeysWithValues: tabViews.map { ($0.item.id, $0) })
        var views: [EditorTabItemView] = []
        for item in items {
            let view: EditorTabItemView
            if let reused = existing.removeValue(forKey: item.id) {
                view = reused
                view.item = item
            } else {
                view = EditorTabItemView(item: item, icon: item.isDiff ? Self.diffIcon : iconProvider.icon(forFileNamed: item.name))
                view.onSelect = { [weak self] id in self?.onSelect?(id) }
                view.onPin = { [weak self] id in self?.onPin?(id) }
                view.onClose = { [weak self] id in self?.onClose?(id) }
                tabContainer.addSubview(view)
            }
            view.isSelected = item.id == selectedID
            views.append(view)
        }
        for removed in existing.values {
            removed.removeFromSuperview()
        }
        tabViews = views
        self.selectedID = selectedID
        for (index, view) in views.enumerated() {
            view.showsTrailingSeparator = index < views.count - 1
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        scrollSelectedTabToVisible()
    }

    /// タブのビュー
    func tabView(for id: ObjectIdentifier) -> EditorTabItemView? {
        tabViews.first { $0.item.id == id }
    }

    // MARK: - レイアウト（あふれ方。設計書 2.3）

    /// タブの幅。バーの幅の等分で、最小幅を下回らない
    static func tabWidth(barWidth: CGFloat, count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return max(minimumTabWidth, barWidth / CGFloat(count))
    }

    override func layout() {
        super.layout()
        let width = scrollView.contentSize.width
        let height = scrollView.contentSize.height
        let tabWidth = Self.tabWidth(barWidth: width, count: tabViews.count)
        // 等分の端数は最後のタブに寄せ、右端に隙間を残さない
        let totalWidth = max(width, tabWidth * CGFloat(tabViews.count))
        tabContainer.frame = NSRect(x: 0, y: 0, width: totalWidth, height: height)
        var x: CGFloat = 0
        for (index, view) in tabViews.enumerated() {
            let isLast = index == tabViews.count - 1
            let w = isLast ? max(totalWidth - x, tabWidth) : tabWidth.rounded(.down)
            view.frame = NSRect(x: x, y: 0, width: w, height: height)
            x += w
        }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    /// 選択中のタブが見えるようにスクロールする
    func scrollSelectedTabToVisible() {
        guard let selectedID, let view = tabView(for: selectedID) else { return }
        view.scrollToVisible(view.bounds)
    }

    // MARK: - アクセシビリティ

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .tabGroup }

    override func accessibilityLabel() -> String? {
        String(localized: "Open Files", comment: "Accessibility label of the tab bar above the editor")
    }

    override func accessibilityIdentifier() -> String {
        Self.accessibilityIdentifierValue
    }

    override func accessibilityChildren() -> [Any]? {
        tabViews
    }

    override func accessibilityTabs() -> [Any]? {
        tabViews
    }
}

/// 上から下へ並べるための、座標が反転したビュー
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// タブバーの 1 つのタブ（設計書 2.3）
final class EditorTabItemView: NSView {
    var item: EditorTabBarItem {
        didSet {
            guard item != oldValue else { return }
            applyItem()
            // 読み上げの名前（編集済み、ディスク上にない）と役割の説明（プレビュー）の変化を VoiceOver に知らせる（NFR-09）
            if item.name != oldValue.name || item.isEdited != oldValue.isEdited
                || item.isMissingOnDisk != oldValue.isMissingOnDisk || item.isPreview != oldValue.isPreview {
                postAccessibilityNotification(.titleChanged)
            }
        }
    }

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            applyAppearance()
            // 選択（値）の変化を VoiceOver に知らせる（⇧⌘] などでフォーカスの外から選んだときも読み直させる。NFR-09）
            postAccessibilityNotification(.valueChanged)
        }
    }

    /// アクセシビリティの通知を出す（テストでは記録に替える）
    var postAccessibilityNotification: @MainActor (NSAccessibility.Notification) -> Void = { _ in }

    /// 右端に区切り線を引くか（最後のタブでは引かない）
    var showsTrailingSeparator = true {
        didSet {
            guard showsTrailingSeparator != oldValue else { return }
            needsDisplay = true
        }
    }

    var onSelect: (@MainActor (ObjectIdentifier) -> Void)?
    var onPin: (@MainActor (ObjectIdentifier) -> Void)?
    var onClose: (@MainActor (ObjectIdentifier) -> Void)?

    let iconView: NSImageView
    let titleField = NSTextField(labelWithString: "")
    /// 左端の閉じるボタン。ポインタが乗っている間だけ見せる（Xcode と同じ。T12）
    let closeButton: NSButton
    /// 未保存の印。閉じるボタンと同じ位置に、ポインタが乗っていない間だけ出す（標準のウィンドウタブと同じ点）
    let editedMarkView: NSImageView
    /// ポインタがタブの上にあるか
    private(set) var isHovering = false {
        didSet {
            guard isHovering != oldValue else { return }
            applyCloseControls()
        }
    }
    private var hoverTrackingArea: NSTrackingArea?

    init(item: EditorTabBarItem, icon: NSImage) {
        self.item = item
        iconView = NSImageView(image: icon)
        let closeImage = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)) ?? NSImage()
        closeButton = NSButton(image: closeImage, target: nil, action: nil)
        let markImage = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 7, weight: .regular)) ?? NSImage()
        editedMarkView = NSImageView(image: markImage)
        // 幅 0 で作ると、並べる前のレイアウトで中の制約（余白、アイコン、名前）と自動の制約がぶつかる。最小幅で作る
        super.init(frame: NSRect(x: 0, y: 0, width: EditorTabBarView.minimumTabWidth, height: EditorTabBarView.height))
        postAccessibilityNotification = { [weak self] notification in
            guard let self else { return }
            NSAccessibility.post(element: self, notification: notification)
        }
        closeButton.target = self
        closeButton.action = #selector(closeButtonClicked(_:))
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.toolTip = String(localized: "Close Tab", comment: "File menu item (Command-W) that closes the selected editor tab")
        // ポインタを乗せたときだけ見えるボタンを VoiceOver で探させない。タブのカスタムアクションで閉じる
        closeButton.setAccessibilityElement(false)
        closeButton.refusesFirstResponder = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        editedMarkView.contentTintColor = .secondaryLabelColor
        editedMarkView.setAccessibilityElement(false)
        editedMarkView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)
        addSubview(editedMarkView)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.maximumNumberOfLines = 1
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(iconView)
        addSubview(titleField)
        // アイコンと名前をまとめて中央に置く。狭ければ名前を中央で省略する
        let group = NSLayoutGuide()
        addLayoutGuide(group)
        let centered = group.centerXAnchor.constraint(equalTo: centerXAnchor)
        centered.priority = .defaultHigh
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            iconView.leadingAnchor.constraint(equalTo: group.leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            titleField.trailingAnchor.constraint(equalTo: group.trailingAnchor),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            centered,
            group.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: 2),
            group.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            editedMarkView.centerXAnchor.constraint(equalTo: closeButton.centerXAnchor),
            editedMarkView.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
        ])
        applyItem()
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 名前の字体。プレビューは斜体（Xcode と同じ）
    static func titleFont(isPreview: Bool) -> NSFont {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        return isPreview ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
    }

    private func applyItem() {
        let font = Self.titleFont(isPreview: item.isPreview)
        titleField.font = font
        if item.isMissingOnDisk {
            // 色だけに頼らず、取り消し線で区別する（T13）
            titleField.attributedStringValue = NSAttributedString(string: item.name, attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            ])
            toolTip = String(
                localized: "\(item.relativePath) — Not on Disk",
                comment: "Tooltip of an editor tab whose file was deleted, moved, or renamed outside the app. The argument is the relative path"
            )
        } else {
            titleField.stringValue = item.name
            toolTip = item.helpText
        }
        applyAppearance()
        applyCloseControls()
    }

    /// 閉じるボタンはポインタが乗っている間だけ、未保存の点は未保存でポインタが乗っていない間だけ出す
    private func applyCloseControls() {
        closeButton.isHidden = !isHovering
        editedMarkView.isHidden = !item.isEdited || isHovering
    }

    @objc private func closeButtonClicked(_ sender: Any?) {
        onClose?(item.id)
    }

    // MARK: - ポインタ

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        // スクロールや並びの変化で、ポインタの下のタブが変わったときも合わせる
        if let window, window.isVisible {
            let location = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            isHovering = bounds.contains(location)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
    }

    private func applyAppearance() {
        titleField.textColor = isSelected && !item.isMissingOnDisk ? .labelColor : .secondaryLabelColor
        iconView.alphaValue = isSelected ? 1 : 0.8
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected {
            // 下のエディタとつなげる
            NSColor.textBackgroundColor.setFill()
            bounds.fill()
        }
        if showsTrailingSeparator {
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onPin?(item.id)
        } else {
            onSelect?(item.id)
        }
    }

    // ウィンドウが手前になくても、1 回のクリックでタブを選べる
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - アクセシビリティ

    override func isAccessibilityElement() -> Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }

    override func accessibilityRoleDescription() -> String? {
        item.isPreview
            ? String(localized: "Preview Tab", comment: "Accessibility role description of a preview tab above the editor. The file in it is replaced when another file is previewed")
            : String(localized: "Tab", comment: "Accessibility role description of a tab above the editor")
    }

    /// 未保存なら「名前、編集済み」（ウィンドウのタイトルの「編集済み」と同じ語）。ディスク上になければ「ディスク上にありません」を添える。
    /// 差分のタブは「名前、差分」（T43）、ディスクとの比較のタブは「名前、ディスクとの比較」（T51）
    override func accessibilityLabel() -> String? {
        if item.isDiskComparison {
            return DiffTabPresentation.diskComparisonTabAccessibilityLabel(name: item.name)
        }
        if item.isProposal {
            return DiffTabPresentation.proposalTabAccessibilityLabel(name: item.name)
        }
        if let scope = item.turnChangeScope {
            return DiffTabPresentation.turnChangeTabAccessibilityLabel(name: item.name, isSession: scope == .session)
        }
        if item.isOutsideWorkspace {
            return DiffTabPresentation.outsideWorkspaceTabAccessibilityLabel(name: item.name)
        }
        if item.isDiff {
            return DiffTabPresentation.tabAccessibilityLabel(name: item.name)
        }
        return switch (item.isEdited, item.isMissingOnDisk) {
        case (true, false):
            String(localized: "\(item.name), Edited", comment: "Accessibility label of an editor tab with unsaved changes. The argument is the file name")
        case (false, true):
            String(localized: "\(item.name), Not on Disk", comment: "Accessibility label of an editor tab whose file is no longer on disk. The argument is the file name")
        case (true, true):
            String(
                localized: "\(item.name), Edited, Not on Disk",
                comment: "Accessibility label of an editor tab with unsaved changes whose file is no longer on disk. The argument is the file name"
            )
        case (false, false):
            item.name
        }
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [NSAccessibilityCustomAction(
            name: String(localized: "Close Tab", comment: "File menu item (Command-W) that closes the selected editor tab")
        ) { [weak self] in
            guard let self else { return false }
            self.onClose?(self.item.id)
            return true
        }]
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: isSelected ? 1 : 0)
    }

    override func accessibilityHelp() -> String? { item.helpText }

    override func accessibilityIdentifier() -> String {
        let prefix = if item.isDiskComparison {
            EditorTabBarView.diskComparisonTabAccessibilityIdentifierPrefix
        } else if item.isProposal {
            EditorTabBarView.proposalTabAccessibilityIdentifierPrefix
        } else if item.turnChangeScope != nil {
            EditorTabBarView.turnChangeTabAccessibilityIdentifierPrefix
        } else if item.isOutsideWorkspace {
            EditorTabBarView.outsideDiffTabAccessibilityIdentifierPrefix
        } else if item.isDiff {
            EditorTabBarView.diffTabAccessibilityIdentifierPrefix
        } else {
            EditorTabBarView.tabAccessibilityIdentifierPrefix
        }
        return prefix + item.relativePath
    }

    override func accessibilityParent() -> Any? {
        var ancestor = superview
        while let view = ancestor, !(view is EditorTabBarView) {
            ancestor = view.superview
        }
        return ancestor ?? super.accessibilityParent()
    }

    override func accessibilityChildren() -> [Any]? { [] }

    override func accessibilityPerformPress() -> Bool {
        onSelect?(item.id)
        return true
    }
}
