import AppKit

/// 中央の領域（仕様 3.1、設計書 2.3）。エディタと差分ビューアのタブを載せる。
///
/// 中身（タブバーと `NSTabViewController`）は T11 で `contentViewController` に設定する。
/// 中身がないときは、ファイルが開かれていないことを示す表示を出す。
/// 下部パネル（設計書 2.3 の縦の `NSSplitView`）は P1 なので作らない。
final class EditorAreaViewController: NSViewController {
    /// UI テストで中央の領域を探すための識別子（NFR-09）
    static let accessibilityIdentifier = "workspace-editor-area"
    /// 中身がないときの表示の識別子
    static let emptyStateAccessibilityIdentifier = "editor-area-empty-state"

    /// 中身がないときの表示
    private(set) lazy var emptyStateLabel: NSTextField = {
        let label = NSTextField(
            labelWithString: String(localized: "No File Open", comment: "Shown in the center of the window when no file is open")
        )
        label.font = .preferredFont(forTextStyle: .title2)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.setAccessibilityIdentifier(Self.emptyStateAccessibilityIdentifier)
        return label
    }()

    /// 中央に載せる中身。nil なら中身がないときの表示を出す。
    var contentViewController: NSViewController? {
        didSet {
            guard contentViewController !== oldValue else { return }
            if let oldValue {
                oldValue.view.removeFromSuperview()
                oldValue.removeFromParent()
            }
            if isViewLoaded {
                showContent()
            }
        }
    }

    override func loadView() {
        let view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityLabel(String(localized: "Editor", comment: "Accessibility label of the center area of the window, and the Editor pane of Settings"))
        view.setAccessibilityIdentifier(Self.accessibilityIdentifier)

        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyStateLabel)
        NSLayoutConstraint.activate([
            emptyStateLabel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            emptyStateLabel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            emptyStateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            emptyStateLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        showContent()
    }

    private func showContent() {
        emptyStateLabel.isHidden = contentViewController != nil
        guard let content = contentViewController, content.view.superview !== view else { return }
        addChild(content)
        content.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content.view)
        NSLayoutConstraint.activate([
            content.view.topAnchor.constraint(equalTo: view.topAnchor),
            content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }
}
