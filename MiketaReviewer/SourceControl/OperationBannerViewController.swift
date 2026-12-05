import AppKit

/// 進行中の操作のバナー（T49。設計書 2.3 の「進行中の操作のバナー」。仕様 GIT-09、NFR-09）。
///
/// 中央の領域の分割項目の上端の付属（`NSSplitViewItem.addTopAlignedAccessoryViewController(_:)`）として、
/// ツールバーのすぐ下、タブバーの上に出す。文書のバナー（タブバーの下、文書ごと。T13）と位置で見分けられ、
/// どのタブを選んでいても、タブがなくても見える。進行中の操作がなければ高さを 0 に畳む（`isHidden`）
final class OperationBannerViewController: NSSplitViewItemAccessoryViewController {
    /// いま出している中身。nil なら畳んでいる
    private(set) var content: OperationBannerContent?
    /// いま出しているバナー
    private(set) var bannerView: EditorBannerView?
    /// ボタンを押したとき
    var onCommand: (@MainActor (OperationBannerContent.Command) -> Void)?

    override func loadView() {
        let view = NSView()
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // バナーが自分で余白と背景を持つので、標準の余白は付けない
        automaticallyAppliesContentInsets = false
        isHidden = content == nil
    }

    /// 中身を当てる。変わらなければ何もしない。
    /// - Returns: 本文が変わって新しく出した（読み上げで知らせる）なら true
    @discardableResult
    func apply(_ newContent: OperationBannerContent?) -> Bool {
        guard newContent != content else { return false }
        let previousMessage = content?.message
        content = newContent
        _ = view
        bannerView?.removeFromSuperview()
        bannerView = nil
        guard let newContent else {
            isHidden = true
            return false
        }
        let banner = EditorBannerView(
            kind: .inProgressOperation,
            style: newContent.hasConflicts ? .warning : .information,
            message: newContent.message,
            actions: newContent.buttons.map { button in
                EditorBannerView.Action(title: button.title) { [weak self] in self?.onCommand?(button.command) }
            },
            onClose: nil
        )
        for (button, control) in zip(newContent.buttons, banner.actionButtons) {
            control.isEnabled = button.isEnabled
            control.toolTip = button.help
            control.setAccessibilityIdentifier(button.command.accessibilityIdentifier)
        }
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: view.topAnchor),
            banner.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        bannerView = banner
        isHidden = false
        return newContent.message != previousMessage
    }

    /// バナーのボタン（`command` のもの）。出していなければ nil
    func button(for command: OperationBannerContent.Command) -> NSButton? {
        guard let content, let index = content.buttons.firstIndex(where: { $0.command == command }) else { return nil }
        return bannerView?.actionButtons[index]
    }
}
