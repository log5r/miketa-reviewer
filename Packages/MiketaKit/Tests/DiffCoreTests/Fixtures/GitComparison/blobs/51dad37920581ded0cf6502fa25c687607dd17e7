import AppKit

/// エディタ部品の全体: `CodeTextView` を入れたスクロールビューと、縦のルーラーに置いた行番号のガター。
///
/// エディタの画面（T11）はこれを載せ、`textView.attach(_:)` で文書を表示する。
final class CodeEditorView: NSScrollView {
    static let accessibilityIdentifierValue = "code-editor"

    let textView: CodeTextView
    let gutter: LineNumberGutter

    init(settings: AppSettings) {
        textView = CodeTextView(settings: settings)
        gutter = LineNumberGutter(textView: textView)
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        documentView = textView
        verticalRulerView = gutter
        hasVerticalRuler = true
        rulersVisible = true
        textView.setWrapsLines(textView.isWrappingLines)
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// スクロールしたら、ガターの行番号を描き直す
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        gutter.needsDisplay = true
    }
}
