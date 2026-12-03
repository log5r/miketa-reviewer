import AppKit
import Observation
import WorkspaceKit

/// コードエディタの本文（設計書 8.1。仕様 ED-01、ED-02、ED-05）。
///
/// TextKit 1 の NSTextView で、非連続レイアウトにする（仕様 7.15、10.5）。文書（`TextDocument`）は
/// `attach(_:)` で載せ、その文書の textStorage（`TextStorageBuffer`）を表示する。文書ごとに textStorage を
/// 保つので、タブを切り替えても編集状態を失わない（T11）。
///
/// 後続のタスクとの境界:
/// - アンドゥ（T12）: 文書ごとの UndoManager は、`delegate`（`NSTextViewDelegate`）の `undoManager(for:)` で返す。
///   このビューは `delegate` を使わないので、エディタの画面のコントローラが受け持つ
/// - ハイライト（T17）: `engine`（`TextEngineAdapter`）に `applyHighlights` を足す
/// - 検索と行への移動（T19）: 標準の検索バー（`usesFindBar`）と `engine.scrollToLine(_:)`
/// - エディタの画面（T11、`DocumentViewController`）: delegate になり、アクセシビリティのラベルを文書のファイル名にする
final class CodeTextView: NSTextView {
    static let accessibilityIdentifierValue = "code-text-view"

    let settings: AppSettings
    /// 表示中の文書。nil なら空の textStorage を表示する
    private(set) var document: TextDocument?
    /// TextKit のエンジンに依存する部分
    private(set) lazy var engine = TextKit1EngineAdapter(textView: self) { [weak self] in
        self?.document?.lineIndex
    }
    /// 本文の体裁（設定のフォントとタブ幅）
    private(set) var textStyle: EditorTextStyle
    /// 行を折り返しているか（いま当てている状態）
    private(set) var isWrappingLines: Bool
    /// このエディタで「行を折り返す」を切り替えたときの値。nil なら設定に従う
    private(set) var wrapsLinesOverride: Bool?

    private var appliedSettings: EditorSettingsSnapshot
    private var settingsTask: Task<Void, Never>?
    /// 最後に描いた現在行の強調の矩形（消すときに描き直す範囲）
    private var lastCurrentLineRect: NSRect?

    /// TextKit 1 の構成（NSTextStorage、NSLayoutManager、NSTextContainer）で作る。
    /// `NSTextView(usingTextLayoutManager: false)` と同じ構成で、サブクラスから指定できる初期化子を使う。
    init(settings: AppSettings) {
        self.settings = settings
        let snapshot = settings.editorSnapshot
        appliedSettings = snapshot
        textStyle = EditorTextStyle(settings: snapshot)
        isWrappingLines = snapshot.wrapsLines

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(textContainer)
        super.init(frame: NSRect(x: 0, y: 0, width: 480, height: 320), textContainer: textContainer)

        configure()
        observeSettings()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        settingsTask?.cancel()
    }

    private func configure() {
        isRichText = false
        importsGraphics = false
        usesFontPanel = false
        usesRuler = false
        allowsUndo = true
        allowsDocumentBackgroundColorChange = false
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        insertionPointColor = .textColor
        textContainerInset = NSSize(width: 0, height: 4)
        isVerticallyResizable = true
        minSize = NSSize(width: 0, height: 0)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        // 文章向けの既定の機能を切る（計画 T10 の注意点）
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        writingToolsBehavior = .none

        typingAttributes = textStyle.typingAttributes
        defaultParagraphStyle = textStyle.paragraphStyle

        // ラベルは載せる側（エディタの画面。T11）が文書のファイル名にする。中央の領域の「エディタ」と二重に読ませない
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
    }

    // MARK: - 文書

    /// 文書を表示する。nil なら空にする。文書のバッファは `TextStorageBuffer` であること。
    ///
    /// 選択は先頭に戻る。カーソルとスクロールの位置の復元は載せる側（T11）が行う。
    func attach(_ document: TextDocument?) {
        let textStorage: NSTextStorage
        if let document {
            guard let buffer = document.buffer as? TextStorageBuffer else {
                preconditionFailure("CodeTextView は TextStorageBuffer の文書だけを表示する")
            }
            applyStyle(to: buffer)
            textStorage = buffer.textStorage
        } else {
            textStorage = NSTextStorage()
        }
        // 差し替えの途中で選択が変わっても、古い文書の行頭の表を新しい本文に当てないよう、先に外す
        self.document = nil
        layoutManager?.replaceTextStorage(textStorage)
        self.document = document
        typingAttributes = textStyle.typingAttributes
        setSelectedRange(NSRange(location: 0, length: 0))
        lastCurrentLineRect = nil
        gutter?.fontDidChange()
        needsDisplay = true
    }

    private func applyStyle(to buffer: TextStorageBuffer) {
        guard buffer.appliedStyle != textStyle else { return }
        textStyle.apply(to: buffer.textStorage, previous: buffer.appliedStyle)
        buffer.appliedStyle = textStyle
    }

    private var gutter: LineNumberGutter? {
        enclosingScrollView?.verticalRulerView as? LineNumberGutter
    }

    /// 挿入位置（選択の始まり）の行。文書がなければ nil
    var insertionPointLine: Int? {
        guard let lineIndex = document?.lineIndex else { return nil }
        return lineIndex.line(containing: min(selectedRange().location, lineIndex.utf16Length))
    }

    // MARK: - 設定

    /// 設定の変化を受け取って当てる（設計書 2.4）。購読はこのビューの寿命に結び付ける
    private func observeSettings() {
        let settings = settings
        settingsTask = Task { [weak self] in
            for await snapshot in Observations({ settings.editorSnapshot }) {
                guard let self else { return }
                self.apply(snapshot)
            }
        }
    }

    /// 設定の値を当てる。変わった項目だけを当てる
    func apply(_ snapshot: EditorSettingsSnapshot) {
        guard snapshot != appliedSettings else { return }
        let previous = appliedSettings
        appliedSettings = snapshot
        if snapshot.font != previous.font || snapshot.tabWidth != previous.tabWidth {
            textStyle = EditorTextStyle(settings: snapshot)
            if let buffer = document?.buffer as? TextStorageBuffer {
                applyStyle(to: buffer)
            }
            typingAttributes = textStyle.typingAttributes
            defaultParagraphStyle = textStyle.paragraphStyle
            gutter?.fontDidChange()
        }
        if snapshot.wrapsLines != previous.wrapsLines, wrapsLinesOverride == nil {
            setWrapsLines(snapshot.wrapsLines)
        }
    }

    // MARK: - 折り返し（ED-02、SET-03）

    /// 表示 > 行を折り返す。このエディタだけを切り替え、設定の値は変えない
    @objc func toggleLineWrapping(_ sender: Any?) {
        wrapsLinesOverride = !isWrappingLines
        setWrapsLines(!isWrappingLines)
    }

    /// 折り返しを当てる。スクロールビューに入っていれば、横のスクローラーも合わせる
    func setWrapsLines(_ wraps: Bool) {
        isWrappingLines = wraps
        guard let textContainer else { return }
        let scrollView = enclosingScrollView
        if wraps {
            scrollView?.hasHorizontalScroller = false
            isHorizontallyResizable = false
            autoresizingMask = [.width]
            textContainer.widthTracksTextView = true
            if let scrollView {
                setFrameSize(NSSize(width: scrollView.contentSize.width, height: frame.height))
            }
            textContainer.size = NSSize(
                width: max(bounds.width - textContainerInset.width * 2, 0),
                height: CGFloat.greatestFiniteMagnitude
            )
        } else {
            scrollView?.hasHorizontalScroller = true
            isHorizontallyResizable = true
            autoresizingMask = [.width, .height]
            textContainer.widthTracksTextView = false
            textContainer.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        needsDisplay = true
        gutter?.needsDisplay = true
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if enclosingScrollView != nil {
            setWrapsLines(isWrappingLines)
        }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleLineWrapping(_:)) {
            menuItem.state = isWrappingLines ? .on : .off
            return true
        }
        return super.validateMenuItem(menuItem)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleLineWrapping(_:)) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    // MARK: - メニューと重なるキー（設計書 2.5）

    /// ⌘↓ は「文末へ移動」。メインメニューのファイル > タブで開く（⌘↓）はキーをビューの `keyDown` より先に受け、
    /// 無効な項目でも消費するので、最初の応答者のときはメニューより先に受けて、通常のキー入力として扱う
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, Self.isMoveToEndOfDocumentKey(event) {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// 修飾キーが ⌘ だけの ↓ か
    static func isMoveToEndOfDocumentKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        return modifiers == .command && event.charactersIgnoringModifiers == MainMenuBuilder.downArrowKeyEquivalent
    }

    // MARK: - 現在行の強調とガターの更新（ED-02）

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let highlight = currentLineRect()
        lastCurrentLineRect = highlight
        guard let highlight, highlight.intersects(rect) else { return }
        NSColor.quaternarySystemFill.setFill()
        highlight.intersection(rect).fill(using: .sourceOver)
    }

    /// 現在行の強調の矩形。選択がなく挿入位置だけのときに、その行（折り返した行の全体）を強調する。
    /// 行が表示範囲の外なら求めない（表示範囲の外のレイアウトを強制しない）
    private func currentLineRect() -> NSRect? {
        guard selectedRanges.count == 1, selectedRange().length == 0, let line = insertionPointLine else { return nil }
        return engine.lineRect(forLine: line)
    }

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        invalidateCurrentLine()
    }

    /// 現在行が変わったかもしれないときに、前後の強調の矩形と、ガターを描き直す
    private func invalidateCurrentLine() {
        gutter?.needsDisplay = true
        if let previous = lastCurrentLineRect {
            setNeedsDisplay(previous, avoidAdditionalLayout: true)
        }
        // textStorage の編集の処理中はレイアウトを求められないので、表示範囲を描き直すだけにする
        guard textStorage?.editedMask.isEmpty ?? true else {
            setNeedsDisplay(visibleRect, avoidAdditionalLayout: true)
            return
        }
        if let current = currentLineRect() {
            setNeedsDisplay(current, avoidAdditionalLayout: true)
        }
    }

    override func didChangeText() {
        super.didChangeText()
        textDidChangeForGutter()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        textDidChangeForGutter()
    }

    override func unmarkText() {
        super.unmarkText()
        textDidChangeForGutter()
    }

    private func textDidChangeForGutter() {
        guard let gutter else { return }
        gutter.updateThickness()
        gutter.needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        gutter?.needsDisplay = true
    }
}
