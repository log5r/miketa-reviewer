import AppKit
import QuickLookUI
import SyntaxKit
import WorkspaceKit

/// 1 つのタブ（`OpenDocument`）の中身（設計書 8.1 の「エディタの画面」）。
///
/// - 中身（`document.content`）を `Observations` で購読し、読み込み中の表示、エディタ、案内のどれかを出す。
///   どれを出すかは `DocumentPresentation` が決める
/// - エディタ（`CodeEditorView`）はタブごとに持ち、文書を読み終えたときに 1 回だけ `attach` する
/// - `CodeTextView` の delegate になり、編集をモデルに知らせ（プレビューを固定にする。ED-10）、
///   カーソルとスクロールの位置を記録する（WS-05）。`undoManager(for:)` で文書ごとの UndoManager を返す（T12）
/// - エディタの上にバナー（`bannerStack`）を積む。T11 は改行コードの混在（ED-05）、T13 は衝突と「ディスク上にない」
/// - 文書を `attach` したときに、シンタックスハイライト（`SyntaxHighlightController`。T17）を作って持つ。言語は文書の
///   名前から決め、名前が変わったら決め直す。タブを閉じたら `stopBackgroundWork()` で止める
final class DocumentViewController: NSViewController {
    let document: OpenDocument
    let documents: OpenDocuments
    let settings: AppSettings
    let locator: WorkspaceFileLocator
    let commands: FileCommandEnvironment
    private let iconProvider: FileTreeIconProvider

    /// 読み込み中の印を出すまでの時間
    var loadingIndicatorDelay = DocumentLoadingView.defaultDelay
    /// 読み込み中の印を出すまでの待ち（テストでは手で進める待ちに替える）
    var loadingIndicatorSleep: DocumentLoadingView.Sleep = DocumentLoadingView.taskSleep

    /// いま出している見せ方
    private(set) var presentation: DocumentPresentation?
    /// エディタ。最初にテキストを出すときに作る
    private(set) var editor: CodeEditorView?
    /// 案内（バイナリ、読めないテキスト、開けなかった）
    private(set) var noticeView: FileNoticeView?
    /// 読み込み中の表示。外したら、印を出す待ちを止める
    private(set) var loadingView: DocumentLoadingView? {
        didSet {
            if oldValue !== loadingView {
                oldValue?.cancelReveal()
            }
        }
    }
    /// エディタの上のバナー
    let bannerStack = NSStackView()
    /// 読み込み中の表示、エディタ、案内を入れる所
    private let contentContainer = NSView()

    /// エディタに載せている文書
    private var attachedDocument: TextDocument?
    /// 載せている文書のシンタックスハイライト（T17）。T13 は再読み込みの後に `rehighlightAll()` を呼べる
    private(set) var highlightController: SyntaxHighlightController?
    /// 記録したカーソルとスクロールの位置を、まだ当てていない
    private(set) var needsViewStateRestore = false
    /// カーソルとスクロールの位置を記録するか。当て終わるまでは記録しない（attach が選択を先頭に戻す変化で上書きしない）
    private var recordsViewState = false
    /// 閉じるボタンで消したバナー。このタブでは出し直さない
    private var dismissedBanners: Set<EditorBannerKind> = []
    private var observationTask: Task<Void, Never>?
    /// 制御しているクイックルックのパネル
    private var controlledPreviewPanel: QLPreviewPanel?
    /// 中身（エディタか案内）を出したら、それを最初の応答者にする（クイックオープンから開いたとき。T20）
    private(set) var wantsContentFocus = false

    init(
        document: OpenDocument,
        documents: OpenDocuments,
        settings: AppSettings,
        locator: WorkspaceFileLocator,
        commands: FileCommandEnvironment,
        iconProvider: FileTreeIconProvider
    ) {
        self.document = document
        self.documents = documents
        self.settings = settings
        self.locator = locator
        self.commands = commands
        self.iconProvider = iconProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observationTask?.cancel()
        highlightController?.stop()
        NotificationCenter.default.removeObserver(self)
    }

    /// タブを閉じた。後ろで動いている作業（シンタックスハイライト）を止める
    func stopBackgroundWork() {
        highlightController?.stop()
    }

    // MARK: - ビュー

    override func loadView() {
        let view = NSView()
        bannerStack.orientation = .vertical
        bannerStack.alignment = .leading
        bannerStack.spacing = 0
        bannerStack.setHuggingPriority(.required, for: .vertical)
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentContainer)
        view.addSubview(bannerStack)
        let emptyBannerHeight = bannerStack.heightAnchor.constraint(equalToConstant: 0)
        emptyBannerHeight.priority = .defaultLow
        NSLayoutConstraint.activate([
            bannerStack.topAnchor.constraint(equalTo: view.topAnchor),
            bannerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bannerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            emptyBannerHeight,
            contentContainer.topAnchor.constraint(equalTo: bannerStack.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyModelChanges()
        observeDocument()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        restoreViewStateIfNeeded()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        applyContentFocusIfNeeded()
    }

    /// 文書の中身と名前の変化を購読する。購読はこのビューコントローラの寿命に結び付ける
    private func observeDocument() {
        let document = document
        observationTask = Task { [weak self] in
            for await _ in Observations({ () -> String in
                _ = document.content
                return document.name
            }) {
                guard let self else { return }
                self.applyModelChanges()
            }
        }
    }

    /// 文書の今の中身を表示に写す（購読から。テストからも呼ぶ）
    func applyModelChanges() {
        guard isViewLoaded else { return }
        let presentation = DocumentPresentation(content: document.content, name: document.name)
        switch (presentation, document.content) {
        case (.editor, .text(let textDocument)):
            showEditor(textDocument)
        case (.notice(let notice), _):
            if self.presentation != presentation {
                showNotice(notice)
            }
        default:
            if self.presentation != .loading {
                showLoading()
            }
        }
        self.presentation = presentation
        editor?.textView.setAccessibilityLabel(document.name)
        // 名前変更（T14）で言語が変わったら付け替える
        highlightController?.setLanguage(LanguageRegistry.language(forFileName: document.name))
        applyContentFocusIfNeeded()
    }

    // MARK: - フォーカス（T20）

    /// 中身を出したら、それを最初の応答者にする。もう出ていれば、すぐに移す
    func focusContentWhenReady() {
        wantsContentFocus = true
        applyContentFocusIfNeeded()
    }

    /// 求めがあり、ウィンドウに載っていて、エディタか案内を出していれば、フォーカスを移す（読み込み中は待つ）
    private func applyContentFocusIfNeeded() {
        guard wantsContentFocus, isViewLoaded, let window = view.window else { return }
        let target: NSView? = editor?.superview != nil ? editor?.textView : noticeView
        guard let target else { return }
        wantsContentFocus = false
        window.makeFirstResponder(target)
    }

    /// 入れる所の中身を `content` だけにする
    private func setContent(_ content: NSView) {
        for subview in contentContainer.subviews where subview !== content {
            subview.removeFromSuperview()
        }
        if content.superview !== contentContainer {
            content.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(content)
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                content.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
                content.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            ])
        }
    }

    private func showLoading() {
        let loading = DocumentLoadingView(delay: loadingIndicatorDelay, sleep: loadingIndicatorSleep)
        loadingView = loading
        noticeView = nil
        setContent(loading)
        removeBanners()
    }

    private func showNotice(_ notice: FileNotice) {
        let view = FileNoticeView(
            notice: notice,
            icon: iconProvider.icon(forFileNamed: document.name),
            onQuickLook: { [weak self] in self?.toggleQuickLook(nil) },
            onOpenWithDefaultApp: { [weak self] in self?.openWithDefaultApp() }
        )
        noticeView = view
        loadingView = nil
        setContent(view)
        removeBanners()
    }

    private func showEditor(_ textDocument: TextDocument) {
        let editor = self.editor ?? makeEditor()
        loadingView = nil
        noticeView = nil
        setContent(editor)
        guard attachedDocument !== textDocument else { return }
        recordsViewState = false
        highlightController?.stop()
        editor.textView.attach(textDocument)
        attachedDocument = textDocument
        highlightController = SyntaxHighlightController(
            textView: editor.textView,
            document: textDocument,
            language: LanguageRegistry.language(forFileName: document.name)
        )
        needsViewStateRestore = true
        updateLineEndingBanner(for: textDocument)
        view.needsLayout = true
    }

    private func makeEditor() -> CodeEditorView {
        let editor = CodeEditorView(settings: settings)
        editor.textView.delegate = self
        editor.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification, object: editor.contentView
        )
        self.editor = editor
        return editor
    }

    // MARK: - カーソルとスクロールの位置（WS-05、設計書 7.2）

    /// 記録した位置を当てる。ビューに大きさが付いてから、1 回だけ
    func restoreViewStateIfNeeded() {
        guard needsViewStateRestore, let editor, editor.superview != nil, editor.contentView.bounds.height > 0,
              let lineIndex = attachedDocument?.lineIndex
        else { return }
        needsViewStateRestore = false
        defer { recordsViewState = true }
        guard let state = document.viewState else { return }
        let textView = editor.textView
        let length = lineIndex.utf16Length
        let lower = min(state.selection.lowerBound, length)
        let upper = min(max(state.selection.upperBound, lower), length)
        textView.setSelectedRange(NSRange(location: lower, length: upper - lower))
        scroll(editor, toFirstVisibleLine: min(state.firstVisibleLine, lineIndex.lineCount - 1))
    }

    /// `line` の行の先頭が上端に来るようにスクロールする
    private func scroll(_ editor: CodeEditorView, toFirstVisibleLine line: Int) {
        let textView = editor.textView
        let clipView = editor.contentView
        guard line > 0, let lineIndex = attachedDocument?.lineIndex else {
            clipView.scroll(to: NSPoint(x: clipView.bounds.minX, y: 0))
            editor.reflectScrolledClipView(clipView)
            return
        }
        // 行の付近をレイアウトして、テキストビューの高さをそこまで伸ばしてから、行の矩形を上端に合わせる
        textView.scrollRangeToVisible(NSRange(location: lineIndex.lineStart(line), length: 0))
        guard let rect = textView.engine.lineFragmentRect(forLine: line) else { return }
        let target = clipView.constrainBoundsRect(NSRect(origin: NSPoint(x: clipView.bounds.minX, y: rect.minY), size: clipView.bounds.size))
        clipView.scroll(to: target.origin)
        editor.reflectScrolledClipView(clipView)
    }

    /// 今のカーソルとスクロールの位置を文書に記録する（同じ値ならモデルは何もしない）
    func recordViewState() {
        guard recordsViewState, !needsViewStateRestore, let editor, let lineIndex = attachedDocument?.lineIndex else { return }
        let textView = editor.textView
        let selection = textView.selectedRange()
        let visible = textView.engine.visibleCharacterRange()
        let firstLine = editor.contentView.bounds.minY <= 0
            ? 0
            : lineIndex.line(containing: min(visible.location, lineIndex.utf16Length))
        document.recordViewState(TextViewState(selection: selection.location..<NSMaxRange(selection), firstVisibleLine: firstLine))
    }

    @objc private func clipViewBoundsDidChange(_ notification: Notification) {
        recordViewState()
    }

    // MARK: - バナー（設計書 8.1）

    /// 出しているバナー（上から）
    var banners: [EditorBannerView] {
        bannerStack.arrangedSubviews.compactMap { $0 as? EditorBannerView }
    }

    private func updateLineEndingBanner(for textDocument: TextDocument) {
        let statistics = textDocument.lineEndingStatistics
        if statistics.isMixed, !dismissedBanners.contains(.mixedLineEndings) {
            showBanner(EditorBannerView(
                kind: .mixedLineEndings,
                style: .information,
                message: LineEndingBannerText.message(for: statistics, newLineEnding: textDocument.newLineEnding),
                onClose: { [weak self] banner in self?.dismissBanner(banner) }
            ))
        } else {
            removeBanner(of: .mixedLineEndings)
        }
    }

    /// バナーを出す。同じ種類のバナーがあれば置き換える（種類ごとに 1 つまで）
    private func showBanner(_ banner: EditorBannerView) {
        removeBanner(of: banner.kind)
        bannerStack.addArrangedSubview(banner)
        banner.widthAnchor.constraint(equalTo: bannerStack.widthAnchor).isActive = true
    }

    private func removeBanner(of kind: EditorBannerKind) {
        for banner in banners where banner.kind == kind {
            bannerStack.removeArrangedSubview(banner)
            banner.removeFromSuperview()
        }
    }

    private func removeBanners() {
        for banner in banners {
            bannerStack.removeArrangedSubview(banner)
            banner.removeFromSuperview()
        }
    }

    private func dismissBanner(_ banner: EditorBannerView) {
        dismissedBanners.insert(banner.kind)
        removeBanner(of: banner.kind)
        // フォーカスが閉じるボタンにあったら、エディタに戻す
        if let editor, view.window?.firstResponder == nil || view.window?.firstResponder === view.window {
            view.window?.makeFirstResponder(editor.textView)
        }
    }

    // MARK: - ファイルに対する操作（仕様 ED-06）

    private var fileURL: URL {
        locator.fileURL(for: document.path)
    }

    /// デフォルトのアプリで開く
    func openWithDefaultApp() {
        commands.openWithDefaultApp(fileURL)
    }

    /// ファイル > クイックルック（⌘Y）と案内のボタン。パネルが開いていれば閉じる。案内を出しているときだけ
    @objc func toggleQuickLook(_ sender: Any?) {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        guard let noticeView, noticeView.notice.offersFileActions else { return }
        // パネルはキーウィンドウの応答者の連鎖から制御する相手を探す
        view.window?.makeFirstResponder(noticeView)
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    /// クイックルックを出せる案内か
    private var offersQuickLook: Bool {
        noticeView?.notice.offersFileActions ?? false
    }
}

// MARK: - メニューの有効・無効

extension DocumentViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleQuickLook(_:)) {
            return offersQuickLook
        }
        return true
    }
}

// MARK: - テキストビューの delegate

extension DocumentViewController: NSTextViewDelegate {
    /// 利用者の編集（入力、ペースト、置換、IME の変換、アンドゥ）。プレビューなら固定にする（ED-10、設計書 2.5）
    func textDidChange(_ notification: Notification) {
        documents.documentWasEdited(document)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        recordViewState()
    }

    /// 文書ごとのアンドゥの履歴（T12。設計書 8.1）。タブを切り替えても履歴が分かれ、保たれる
    func undoManager(for view: NSTextView) -> UndoManager? {
        attachedDocument?.undoManager
    }
}

// MARK: - クイックルック（仕様 ED-06）

extension DocumentViewController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    // パネルの制御のメソッドは NSObject のカテゴリで、隔離が付いていない。パネルはメインスレッドから呼ぶ
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { offersQuickLook }
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            controlledPreviewPanel = panel
            panel.dataSource = self
            panel.delegate = self
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            controlledPreviewPanel = nil
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        offersQuickLook ? 1 : 0
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        offersQuickLook && index == 0 ? fileURL as NSURL : nil
    }

    /// パネルが開くときと閉じるときに、案内のアイコンから広がるようにする
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let noticeView, let window = noticeView.window else { return .zero }
        let icon = noticeView.iconView
        return window.convertToScreen(icon.convert(icon.bounds, to: nil))
    }
}
