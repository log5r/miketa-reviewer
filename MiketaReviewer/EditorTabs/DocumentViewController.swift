import AppKit
import DiffCore
import os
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
/// - エディタの上にバナー（`bannerStack`）を積む。T11 は改行コードの混在（ED-05）、T13 は衝突、「ディスク上にない」、自動保存の失敗。
///   T13 のバナーは文書の `diskStatus` と `autosaveFailure` を購読して出し入れする（設計書 8.1）
/// - 文書を `attach` したときに、シンタックスハイライト（`SyntaxHighlightController`。T17）を作って持つ。言語は文書の
///   名前から決め、名前が変わったら決め直す。タブを閉じたら `stopBackgroundWork()` で止める
/// - 相手の口（`changeMarkerBaseProvider`）があれば、`attach` したときにガターの変更マーカー（`ChangeMarkerController`。T50）を
///   作って持つ。印のクリックとメニューの「現在の行の変更を表示」でポップオーバーを出す
final class DocumentViewController: NSViewController {
    let document: OpenDocument
    let documents: OpenDocuments
    let settings: AppSettings
    let locator: WorkspaceFileLocator
    let commands: FileCommandEnvironment
    private let iconProvider: FileTreeIconProvider
    /// ガターの変更マーカーの相手の口（T50。`RepositoryModel`）。nil なら印を出さない
    let changeMarkerBaseProvider: (any ChangeMarkerBaseProviding)?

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
    private(set) var attachedDocument: TextDocument?
    /// 載せている文書のシンタックスハイライト（T17）。T13 は再読み込みの後に `rehighlightAll()` を呼べる
    private(set) var highlightController: SyntaxHighlightController?
    /// 載せている文書のガターの変更マーカー（T50）
    private(set) var changeMarkerController: ChangeMarkerController?
    /// 出している変更マーカーのポップオーバー
    private(set) var changeMarkerPopover: NSPopover?
    /// VoiceOver のローター「変更」の受け手（T50）
    private var changeMarkerRotor: ChangeMarkerRotor?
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

    /// バナーの「タブを閉じる」。ウィンドウの閉じる流れ（未保存の確認）を通す（T13。設計書 2.2）
    var onCloseRequest: (@MainActor (OpenDocument) -> Void)?
    /// 自動保存の失敗のバナーの「保存」。ウィンドウの保存（表せない文字の確認、失敗のシート）を通す
    var onSaveRequest: (@MainActor (OpenDocument) -> Void)?
    /// ディスク上にないバナーの「保存して作り直す」
    var onRecreateRequest: (@MainActor (OpenDocument) -> Void)?
    /// ディスクとの関係の購読（T13）
    private var diskObservationTask: Task<Void, Never>?
    /// 出している自動保存の失敗のバナーの番号
    private var shownAutosaveFailureSerial: UInt64?
    /// 閉じるボタンで消した自動保存の失敗の番号。同じ失敗は出し直さない
    private var dismissedAutosaveFailureSerial: UInt64?
    /// 最後に見た指紋（読み直しと保存で、改行コードの混在のバナーを見直す）
    private var lastDiskFingerprint: DiskFingerprint?
    /// 「自分の変更を保持」「ディスクの内容を読み込む」の Task（テストが待つ）
    private(set) var bannerActionTask: Task<Void, Never>?

    // レビューコメント（T72。`DocumentViewController+ReviewComments`）
    /// コメントの下書き。nil ならコメントを付けない
    let reviewComments: ReviewComments?
    /// コメントを消す確認（テストで差し替える）
    let reviewCommentPrompter: any ReviewCommentPrompting
    /// 出しているコメントのポップオーバーと、その中身、その行（0 始まり）
    var commentPopover: NSPopover?
    var commentPopoverController: EditorCommentPopoverController?
    var commentPopoverLine: Int?
    /// 下書きの購読
    var commentsObservationTask: Task<Void, Never>?
    /// エディタを出したら見せるコメント（下書きの一覧の「開く」）
    var pendingCommentReveal: ReviewCommentID?
    /// 確かめている削除（テストが待つ）
    var commentDeletionTask: Task<Void, Never>?

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "EditorTabs.document")

    init(
        document: OpenDocument,
        documents: OpenDocuments,
        settings: AppSettings,
        locator: WorkspaceFileLocator,
        commands: FileCommandEnvironment,
        iconProvider: FileTreeIconProvider,
        changeMarkerBaseProvider: (any ChangeMarkerBaseProviding)? = nil,
        reviewComments: ReviewComments? = nil,
        reviewCommentPrompter: any ReviewCommentPrompting = ReviewCommentAlert()
    ) {
        self.reviewComments = reviewComments
        self.reviewCommentPrompter = reviewCommentPrompter
        self.document = document
        self.documents = documents
        self.settings = settings
        self.locator = locator
        self.commands = commands
        self.iconProvider = iconProvider
        self.changeMarkerBaseProvider = changeMarkerBaseProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observationTask?.cancel()
        diskObservationTask?.cancel()
        highlightController?.stop()
        changeMarkerController?.stop()
        commentsObservationTask?.cancel()
        commentDeletionTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// タブを閉じた。後ろで動いている作業（シンタックスハイライト、変更マーカー）を止める
    func stopBackgroundWork() {
        highlightController?.stop()
        changeMarkerController?.stop()
        changeMarkerPopover?.close()
        commentsObservationTask?.cancel()
        commentsObservationTask = nil
        commentPopover?.close()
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
        // アクセシビリティの子の順（VoiceOver が読む順）を、上から下の見た目の順に揃える
        view.addSubview(bannerStack)
        view.addSubview(contentContainer)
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
        observeReviewComments()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        restoreViewStateIfNeeded()
        applyPendingCommentRevealIfPossible()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        applyContentFocusIfNeeded()
    }

    /// 文書の中身と名前の変化、ディスクとの関係（T13）を購読する。購読はこのビューコントローラの寿命に結び付ける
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
        diskObservationTask = Task { [weak self] in
            for await _ in Observations({ DiskBannerInputs(document) }) {
                guard let self else { return }
                self.applyDiskState()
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
        applyDiskState()
        editor?.textView.setAccessibilityLabel(document.name)
        // 名前変更（T14）で言語が変わったら付け替える
        highlightController?.setLanguage(LanguageRegistry.language(forFileName: document.name))
        applyContentFocusIfNeeded()
    }

    // MARK: - フォーカス（T20）

    /// 中身を出したら、それを最初の応答者にする。もう出ていれば、すぐに移す
    ///
    /// - Parameters:
    ///   - line: 挿入位置を置く行（1 始まり）。読み込みと表示の状態の復元を待ってから置く（T65）
    ///   - column: 桁（1 始まり。UTF-16 の単位）。行の長さに収める
    func focusContentWhenReady(line: Int? = nil, column: Int? = nil) {
        wantsContentFocus = true
        pendingLocation = line.map { (line: $0, column: column) }
        applyContentFocusIfNeeded()
    }

    /// 求めがあり、ウィンドウに載っていて、エディタか案内を出していれば、フォーカスを移す（読み込み中は待つ）
    private func applyContentFocusIfNeeded() {
        applyPendingLocationIfPossible()
        guard wantsContentFocus, isViewLoaded, let window = view.window else { return }
        let target: NSView? = editor?.superview != nil ? editor?.textView : noticeView
        guard let target else { return }
        // 行を待っている間（表示の状態の復元の前）は、フォーカスも待つ
        if pendingLocation != nil, target === editor?.textView { return }
        wantsContentFocus = false
        window.makeFirstResponder(target)
    }

    /// 求められた行（T65）。エディタを出して、表示の状態を復元した後に置く。案内（バイナリなど）を出したら捨てる
    private(set) var pendingLocation: (line: Int, column: Int?)?

    private func applyPendingLocationIfPossible() {
        guard let location = pendingLocation, isViewLoaded else { return }
        if editor?.superview == nil {
            if noticeView?.superview != nil { pendingLocation = nil }
            return
        }
        guard let textView = editor?.textView, !needsViewStateRestore, textView.document != nil else { return }
        pendingLocation = nil
        textView.moveInsertionPoint(toLine: location.line - 1, column: location.column.map { $0 - 1 })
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
        startChangeMarkers(for: textDocument, in: editor)
        startReviewComments(in: editor)
        needsViewStateRestore = true
        lastDiskFingerprint = textDocument.diskFingerprint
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

    // MARK: - ガターの変更マーカー（T50。仕様 ED-07）

    /// 文書を載せたときに、変更マーカーを作り直す。相手の口がなければ何もしない
    private func startChangeMarkers(for textDocument: TextDocument, in editor: CodeEditorView) {
        changeMarkerPopover?.close()
        changeMarkerController?.stop()
        changeMarkerController = nil
        editor.gutter.changeMarkers = []
        guard let provider = changeMarkerBaseProvider else { return }
        let document = document
        let controller = ChangeMarkerController(
            document: textDocument, textView: editor.textView, provider: provider, path: { document.path }
        )
        controller.onChange = { [weak self] in
            guard let self, let editor = self.editor else { return }
            editor.gutter.changeMarkers = self.changeMarkerController?.markers ?? []
        }
        changeMarkerController = controller
        editor.gutter.onMarkerClick = { [weak self] marker, rect in
            self?.showChangePopover(for: marker, at: rect)
        }
        let rotor = ChangeMarkerRotor(textView: editor.textView) { [weak self] in
            self?.changeMarkerController?.markers ?? []
        }
        changeMarkerRotor = rotor
        editor.textView.setAccessibilityCustomRotors([rotor.makeRotor()])
    }

    /// 印のポップオーバーを出す（`rect` はガターの座標の印の矩形）。差分はいまの比較から作る
    func showChangePopover(for marker: ChangeMarker, at rect: NSRect) {
        guard let controller = changeMarkerController, let comparison = controller.comparison, let editor,
              comparison.markers.contains(marker)
        else { return }
        changeMarkerPopover?.close()
        let content = ChangeMarkerPopoverController(
            comparison: comparison,
            marker: marker,
            title: document.name,
            style: editor.textView.textStyle,
            language: LanguageRegistry.language(forFileName: document.name),
            canRevert: controller.isUpToDate && editor.textView.isEditable,
            onRevert: { [weak self] marker in self?.revertChange(marker) }
        )
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = content
        popover.show(relativeTo: rect, of: editor.gutter, preferredEdge: .maxX)
        changeMarkerPopover = popover
        let description = ChangeMarkerPresentation.description(of: marker, lineCount: attachedDocument?.lineIndex.lineCount ?? 0)
        content.view.setAccessibilityLabel("\(ChangeMarkerPresentation.popoverTitle), \(description)")
    }

    /// ポップオーバーの「元に戻す」。バッファを HEAD の行に戻し（アンドゥできる）、エディタにフォーカスを戻す
    func revertChange(_ marker: ChangeMarker) {
        changeMarkerController?.revert(marker)
        changeMarkerPopover?.close()
        changeMarkerPopover = nil
        if let textView = editor?.textView {
            view.window?.makeFirstResponder(textView)
        }
    }

    /// 挿入位置の行の印（メニューの「現在の行の変更を表示」の対象）
    var changeMarkerAtInsertionPoint: ChangeMarker? {
        guard let controller = changeMarkerController, controller.comparison != nil,
              let line = editor?.textView.insertionPointLine
        else { return nil }
        return controller.marker(atLine: line)
    }

    /// ソース管理 > 現在の行の変更を表示（キーボードと VoiceOver から開く入口）
    @objc func showChangeForCurrentLine(_ sender: Any?) {
        guard let marker = changeMarkerAtInsertionPoint, let editor, let lineIndex = attachedDocument?.lineIndex else {
            NSSound.beep()
            return
        }
        editor.textView.scrollRangeToVisible(ChangeMarkerRotor.targetRange(of: marker, in: lineIndex))
        let lines = GutterLines.lines(in: editor.textView.engine.visibleCharacterRange(), lineIndex: lineIndex)
        guard let rect = editor.gutter.markerRect(for: marker, visibleLines: lines) else { return }
        showChangePopover(for: marker, at: rect)
    }

    // MARK: - カーソルとスクロールの位置（WS-05、設計書 7.2）

    /// 記録した位置を当てる。ビューに大きさが付いてから、1 回だけ
    func restoreViewStateIfNeeded() {
        guard needsViewStateRestore, let editor, editor.superview != nil, editor.contentView.bounds.height > 0,
              let lineIndex = attachedDocument?.lineIndex
        else { return }
        needsViewStateRestore = false
        defer {
            recordsViewState = true
            // 求められた行は、復元した位置より優先する（T65）
            applyContentFocusIfNeeded()
        }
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
            // 出たときだけ読み上げる（再読み込みで文言を差し替えるたびには読まない。NFR-09）
            let isNew = !hasBanner(of: .mixedLineEndings)
            showBanner(EditorBannerView(
                kind: .mixedLineEndings,
                style: .information,
                message: LineEndingBannerText.message(for: statistics, newLineEnding: textDocument.newLineEnding),
                onClose: { [weak self] banner in self?.dismissBanner(banner) }
            ), announcing: isNew)
        } else {
            removeBanner(of: .mixedLineEndings)
        }
    }

    /// バナーを出す。同じ種類のバナーがあれば置き換える（種類ごとに 1 つまで）。種類の順（`EditorBannerKind` の宣言の順）に積む
    private func showBanner(_ banner: EditorBannerView) {
        removeBanner(of: banner.kind)
        let order = EditorBannerKind.allCases
        let rank = order.firstIndex(of: banner.kind) ?? order.endIndex
        let index = banners.firstIndex { (order.firstIndex(of: $0.kind) ?? order.endIndex) > rank } ?? banners.count
        bannerStack.insertArrangedSubview(banner, at: index)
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
        shownAutosaveFailureSerial = nil
    }

    // MARK: - 外部変更と自動保存のバナー（T13。仕様 ED-04、ED-08。設計書 8.1）

    /// 文書のディスクとの関係を、バナーに写す（購読から。テストからも呼ぶ）。エディタを出しているときだけ出す
    func applyDiskState() {
        guard isViewLoaded, presentation == .editor, let textDocument = attachedDocument, document.textDocument === textDocument else {
            return
        }
        if textDocument.diskFingerprint != lastDiskFingerprint {
            // 読み直しと保存で本文の改行コードが変わりうる
            lastDiskFingerprint = textDocument.diskFingerprint
            updateLineEndingBanner(for: textDocument)
        }
        switch document.diskStatus {
        case .present:
            removeBanner(of: .diskConflict)
            removeBanner(of: .missingOnDisk)
        case .conflict:
            removeBanner(of: .missingOnDisk)
            if !hasBanner(of: .diskConflict) {
                showBanner(makeConflictBanner(), announcing: true)
            }
        case .missing:
            removeBanner(of: .diskConflict)
            if !hasBanner(of: .missingOnDisk) {
                showBanner(makeMissingBanner(), announcing: true)
            }
        }
        updateAutosaveFailureBanner(for: textDocument)
    }

    private func hasBanner(of kind: EditorBannerKind) -> Bool {
        banners.contains { $0.kind == kind }
    }

    /// バナーを出し、選択中のタブなら VoiceOver に読み上げを求める（画面を見ないと気づけないため）
    private func showBanner(_ banner: EditorBannerView, announcing: Bool) {
        showBanner(banner)
        guard announcing, documents.selected === document else { return }
        NSAccessibility.post(
            element: view.window ?? banner,
            notification: .announcementRequested,
            userInfo: [
                .announcement: banner.messageField.stringValue,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private func makeConflictBanner() -> EditorBannerView {
        EditorBannerView(
            kind: .diskConflict,
            style: .warning,
            message: String(
                localized: "This file was changed on disk. The editor has unsaved changes.",
                comment: "Banner above the editor when the open file changed on disk while it has unsaved changes"
            ),
            actions: [
                EditorBannerView.Action(
                    title: String(
                        localized: "Keep My Changes",
                        comment: "Banner button that keeps the editor's unsaved changes. The next save overwrites the file on disk"
                    ),
                    handler: { [weak self] in self?.keepLocalChanges() }
                ),
                EditorBannerView.Action(
                    title: String(
                        localized: "Load Disk Version",
                        comment: "Banner button that replaces the editor's contents with the file on disk. It can be undone"
                    ),
                    handler: { [weak self] in self?.reloadFromDisk() }
                ),
                EditorBannerView.Action(
                    title: DiffTabPresentation.compareTitle,
                    handler: { [weak self] in self?.compareWithDisk() }
                ),
            ],
            onClose: nil
        )
    }

    private func makeMissingBanner() -> EditorBannerView {
        EditorBannerView(
            kind: .missingOnDisk,
            style: .warning,
            message: String(
                localized: "This file is no longer on disk. It may have been moved, renamed, or deleted.",
                comment: "Banner above the editor when the open file no longer exists on disk"
            ),
            actions: [
                EditorBannerView.Action(
                    title: String(
                        localized: "Save to Re-create",
                        comment: "Banner button that saves the editor's contents to the original path of a file that no longer exists"
                    ),
                    handler: { [weak self] in
                        guard let self else { return }
                        self.onRecreateRequest?(self.document)
                    }
                ),
                EditorBannerView.Action(
                    title: String(localized: "Close Tab", comment: "File menu item (Command-W) that closes the selected editor tab"),
                    handler: { [weak self] in
                        guard let self else { return }
                        self.onCloseRequest?(self.document)
                    }
                ),
            ],
            onClose: nil
        )
    }

    /// 自動保存の失敗のバナー。未保存の変更がなくなったら出さない。閉じた失敗は出し直さない
    private func updateAutosaveFailureBanner(for textDocument: TextDocument) {
        guard let failure = document.autosaveFailure, textDocument.hasUnsavedChanges,
              failure.serial != dismissedAutosaveFailureSerial
        else {
            removeBanner(of: .autosaveFailed)
            shownAutosaveFailureSerial = nil
            return
        }
        guard failure.serial != shownAutosaveFailureSerial else { return }
        shownAutosaveFailureSerial = failure.serial
        showBanner(EditorBannerView(
            kind: .autosaveFailed,
            style: .warning,
            message: ErrorPresenter.autosaveFailureMessage(name: document.name, result: failure.result),
            actions: [
                EditorBannerView.Action(
                    // 保存の確認とメニューの「保存」と同じ語
                    title: String(localized: "Save", comment: "Button in the unsaved changes alert, and the File menu item"),
                    handler: { [weak self] in
                        guard let self else { return }
                        self.onSaveRequest?(self.document)
                    }
                ),
            ],
            onClose: { [weak self] banner in
                guard let self else { return }
                self.dismissedAutosaveFailureSerial = failure.serial
                self.shownAutosaveFailureSerial = nil
                self.removeBanner(of: banner.kind)
                self.returnFocusToEditorIfNeeded()
            }
        ), announcing: true)
    }

    /// 「自分の変更を保持」
    func keepLocalChanges() {
        let documents = documents
        let document = document
        bannerActionTask = Task {
            await documents.keepLocalChanges(document)
        }
    }

    /// 「ディスクの内容を読み込む」。読めなかったら音で知らせる（暫定。ファイルがなければ、ディスク上にないバナーに替わる）
    func reloadFromDisk() {
        let documents = documents
        let document = document
        bannerActionTask = Task {
            let result = await documents.reloadFromDisk(document)
            switch result {
            case .reloaded, .missing, .cancelled:
                break
            case .notText, .failed:
                Self.logger.error("Could not load the disk version: \(String(describing: result), privacy: .private)")
                NSSound.beep()
            }
        }
    }

    /// 「比較する」（T51。仕様 ED-04、DF-19）。ディスクの内容とエディタの内容の差分を、ディスクとの比較のタブで開く
    func compareWithDisk() {
        documents.openDiskComparison(for: document)
    }

    private func dismissBanner(_ banner: EditorBannerView) {
        dismissedBanners.insert(banner.kind)
        removeBanner(of: banner.kind)
        returnFocusToEditorIfNeeded()
    }

    /// フォーカスが閉じたバナーのボタンにあったら、エディタに戻す
    private func returnFocusToEditorIfNeeded() {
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
        if menuItem.action == #selector(showChangeForCurrentLine(_:)) {
            return changeMarkerAtInsertionPoint != nil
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

/// バナーに写す文書の状態（購読の値。T13）
private struct DiskBannerInputs: Equatable {
    var diskStatus: DiskStatus
    var autosaveFailureSerial: UInt64?
    var hasUnsavedChanges: Bool
    var diskFingerprint: DiskFingerprint?

    @MainActor
    init(_ document: OpenDocument) {
        diskStatus = document.diskStatus
        autosaveFailureSerial = document.autosaveFailure?.serial
        hasUnsavedChanges = document.textDocument?.hasUnsavedChanges ?? false
        diskFingerprint = document.textDocument?.diskFingerprint
    }
}
