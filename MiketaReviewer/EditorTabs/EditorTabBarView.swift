import AppKit

/// タブバーに出す 1 つのタブの内容
struct EditorTabBarItem: Equatable {
    /// タブの同一性（文書の同一性）
    var id: ObjectIdentifier
    /// ファイル名
    var name: String
    /// 相対パス（ツールチップと、UI テストの識別子）
    var relativePath: String
    /// プレビュータブか（名前を斜体にする。仕様 ED-10）
    var isPreview: Bool
}

/// 中央のタブバー（設計書 2.3）。Xcode に倣った軽いビュー。
///
/// - 背景は見出しの素材（`NSVisualEffectView` の `.headerView`）と下端の区切り線。色はセマンティックカラーだけを使い、
///   「透明度を下げる」「コントラストを上げる」はシステムの素材と色に任せる
/// - タブの幅はバーの幅を等分し、最小幅を下回るときは最小幅で並べて横にスクロールする（スクローラーは出さない）
/// - クリックで選び、ダブルクリックで固定にする。どちらもモデルに伝えるだけで、表示は `update(items:selectedID:)` で変わる
/// - アクセシビリティ: バーは `tabGroup`、タブは `radioButton`（値は選択中なら 1、役割の説明は「タブ」か「プレビュータブ」）
final class EditorTabBarView: NSView {
    static let accessibilityIdentifierValue = "editor-tab-bar"
    /// タブの識別子の接頭辞。続けて相対パスを付ける（NFR-09）
    static let tabAccessibilityIdentifierPrefix = "editor-tab:"
    /// バーの高さ
    static let height: CGFloat = 30
    /// タブの最小幅
    static let minimumTabWidth: CGFloat = 120

    /// タブをクリックした（選ぶ）
    var onSelect: (@MainActor (ObjectIdentifier) -> Void)?
    /// タブをダブルクリックした（固定にする）
    var onPin: (@MainActor (ObjectIdentifier) -> Void)?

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
                view = EditorTabItemView(item: item, icon: iconProvider.icon(forFileNamed: item.name))
                view.onSelect = { [weak self] id in self?.onSelect?(id) }
                view.onPin = { [weak self] id in self?.onPin?(id) }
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
        }
    }

    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            applyAppearance()
        }
    }

    /// 右端に区切り線を引くか（最後のタブでは引かない）
    var showsTrailingSeparator = true {
        didSet {
            guard showsTrailingSeparator != oldValue else { return }
            needsDisplay = true
        }
    }

    var onSelect: (@MainActor (ObjectIdentifier) -> Void)?
    var onPin: (@MainActor (ObjectIdentifier) -> Void)?

    let iconView: NSImageView
    let titleField = NSTextField(labelWithString: "")

    init(item: EditorTabBarItem, icon: NSImage) {
        self.item = item
        iconView = NSImageView(image: icon)
        super.init(frame: .zero)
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
            group.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            group.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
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
        titleField.stringValue = item.name
        titleField.font = Self.titleFont(isPreview: item.isPreview)
        toolTip = item.relativePath
    }

    private func applyAppearance() {
        titleField.textColor = isSelected ? .labelColor : .secondaryLabelColor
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

    override func accessibilityLabel() -> String? { item.name }

    override func accessibilityValue() -> Any? {
        NSNumber(value: isSelected ? 1 : 0)
    }

    override func accessibilityHelp() -> String? { item.relativePath }

    override func accessibilityIdentifier() -> String {
        EditorTabBarView.tabAccessibilityIdentifierPrefix + item.relativePath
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
