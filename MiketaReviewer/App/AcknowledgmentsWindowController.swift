import AppKit

/// 第三者のライセンス表記を見せるウィンドウ（ヘルプ > 謝辞。設計書 1.1、NFR-18）。
///
/// 読み取り専用で選択とコピーができるテキストに、同梱した表記の全文を入れる。アプリに 1 つだけ作り、
/// 閉じても破棄せず、次に開くときに同じウィンドウを前面に出す。
final class AcknowledgmentsWindowController: NSWindowController {
    static let windowIdentifier = "acknowledgmentsWindow"
    static let textViewIdentifier = "acknowledgmentsText"
    private static let frameAutosaveName = "Acknowledgments"

    /// ヘルプメニューの項目、ウィンドウのタイトル、テキストのアクセシビリティのラベルに共通の名前
    static var title: String {
        String(localized: "Acknowledgments", comment: "Help menu item and title of the window that shows third-party licenses")
    }

    /// 表記を入れたテキスト
    let textView: NSTextView

    init(notices: ThirdPartyNotices) {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // scrollableTextView() は NSTextView を入れて返す
        textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFontPanel = false
        textView.textContainerInset = NSSize(width: 12, height: 12)
        // ライセンスの全文は 80 桁前後で改行されているので、等幅で見せる
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.string = notices.text
        textView.setAccessibilityLabel(Self.title)
        textView.setAccessibilityIdentifier(Self.textViewIdentifier)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = Self.title
        window.contentView = scrollView
        window.contentMinSize = NSSize(width: 360, height: 240)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        window.setAccessibilityIdentifier(Self.windowIdentifier)
        // ワークスペースのウィンドウのタブに入れない
        window.tabbingMode = .disallowed
        window.center()
        window.setFrameAutosaveName(Self.frameAutosaveName)
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
