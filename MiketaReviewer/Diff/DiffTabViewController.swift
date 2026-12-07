import AppKit
import DiffCore
import GitKit
import SyntaxKit
import WorkspaceKit

/// 中央のタブの中身（エディタか差分）。`EditorTabsViewController` が文書の同一性で突き合わせる（T43）
@MainActor
protocol EditorTabContent: NSViewController {
    var document: OpenDocument { get }
    /// タブを閉じた。購読や待ちを止める
    func stopBackgroundWork()
}

extension DocumentViewController: EditorTabContent {}

/// 差分のタブ（T43。設計書 2.5 の「差分のタブ」。仕様 DF-13、DF-17、WS-05）。
///
/// 上に比較対象の切り替え（ポップアップボタン）、その下に未保存の変更のバナー（K8）と注記（DF-17）、
/// 残りに差分ビュー（T42）か、差分を出さないときの案内を置く。モデル（`DiffDocument`）を購読して写す。
///
/// ディスクとの比較のタブ（T51。仕様 DF-19）にも使う。そのときは比較対象の代わりに「エディタ対ディスク」の見出しを出し、
/// 未保存の変更のバナーと選んだ変更の操作は出さない。編集の提案のタブ（T68。仕様 AG-07）では「編集の提案」の見出しと、
/// 承認、拒否、編集して承認のボタンを出す（応答者の連鎖でウィンドウのコントローラに送る）
final class DiffTabViewController: NSViewController, EditorTabContent, NSMenuItemValidation, NSToolbarItemValidation {
    static let comparisonAccessibilityIdentifier = "diff-comparison"
    static let diskComparisonTitleAccessibilityIdentifier = "diff-disk-comparison-title"
    static let proposalTitleAccessibilityIdentifier = "diff-proposal-title"
    static let proposalEditAndApproveAccessibilityIdentifier = "diff-proposal-edit-approve"
    static let proposalDenyAccessibilityIdentifier = "diff-proposal-deny"
    static let proposalApproveAccessibilityIdentifier = "diff-proposal-approve"

    let document: OpenDocument
    let documents: OpenDocuments
    let settings: AppSettings
    /// 選んだ変更の操作の受け手（T46）。nil なら操作を出さない
    let lineOperator: (any DiffLineOperating)?
    private let prompter: any ChangesPrompting
    /// レビューコメントの下書き（T71）。nil ならコメントを付けない
    let reviewComments: ReviewComments?
    let commentPrompter: any ReviewCommentPrompting

    let comparisonPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    /// ディスクとの比較のタブの見出し（T51）。比較対象のポップアップの代わりに出す
    let diskComparisonTitleField = NSTextField(labelWithString: DiffTabPresentation.diskComparisonTitle)
    /// ターンの差分のタブ（T70）の見出し。比較対象のポップアップの代わりに出す
    lazy var turnChangeTitleField = NSTextField(
        labelWithString: document.turnChange.map { DiffTabPresentation.turnChangeTitle($0.scope) } ?? ""
    )
    static let turnChangeTitleAccessibilityIdentifier = "diff-turn-title"
    /// ターンの差分で採否を読み替えられないときの「未ステージの差分を開く」（T73）
    lazy var openUnstagedDiffButton = NSButton(
        title: DiffTabPresentation.openUnstagedDiffTitle, target: self, action: #selector(openUnstagedDiff(_:))
    )
    static let openUnstagedDiffAccessibilityIdentifier = "diff-turn-open-unstaged"
    /// 編集の提案のタブ（T68）の見出しとボタン
    let proposalTitleField = NSTextField(labelWithString: DiffTabPresentation.proposalTitle)
    let editAndApproveButton = NSButton(
        title: AgentStrings.editAndApprove, target: nil, action: #selector(WorkspaceWindowController.reviseEditProposal(_:))
    )
    let denyProposalButton = NSButton(title: AgentStrings.deny, target: nil, action: #selector(WorkspaceWindowController.denyEditProposal(_:)))
    let approveProposalButton = NSButton(
        title: AgentStrings.approve, target: nil, action: #selector(WorkspaceWindowController.approveEditProposal(_:))
    )
    let notesStack = NSStackView()
    let bannerStack = NSStackView()
    private let contentContainer = NSView()
    /// 差分ビュー。テキストの差分を出しているときだけ
    private(set) var diffViewController: DiffViewController?
    /// 差分を出さないときの案内
    private(set) var noticeView: DiffNoticeView?
    private(set) var loadingView: DocumentLoadingView?
    private(set) var unsavedBanner: EditorBannerView?
    /// 差分ビューに渡した差分。同じ結果で組み立て直さない
    private var appliedDiff: FileDiff?
    /// 差分ビューに渡した差分を計算したときの前提（T46）。テキストの差分でなければ nil
    private(set) var appliedEditBasis: DiffEditBasis?
    /// 差分を出したら見せる変更（次・前のファイルへ移ったとき。T45）
    private(set) var pendingLanding: DiffViewController.ChangeLanding?
    private var observationTask: Task<Void, Never>?
    /// 設定（文脈行数、行内差分の粒度。T52）の購読
    private var settingsObservationTask: Task<Void, Never>?
    /// 実行中の選んだ変更の操作（T46。同時に 2 つ始めない）
    private(set) var operationTask: Task<Void, Never>?
    /// コメントの下書きの購読（T71）
    private var commentsObservationTask: Task<Void, Never>?
    /// 差分を出したら見せるコメント（T71）
    struct CommentReveal {
        let id: ReviewCommentID
        let source: ReviewCommentSource?
        let showExcerpt: (ReviewComment) -> Void
    }
    private(set) var pendingCommentReveal: CommentReveal?
    /// 保存時とは別の比較で開いたコメントと、その表示先。
    private var alternateCommentSources: [ReviewCommentID: ReviewCommentSource] = [:]
    /// 確かめている削除（T71）
    private(set) var commentDeletionTask: Task<Void, Never>?
    /// 差分ビューにコメントを渡したときの比較（T71）
    private(set) var appliedCommentSource: ReviewCommentSource?
    /// 比較を切り替えたときに預かった、書いている途中の入力（元の比較ごと。T71）
    private(set) var stashedCommentInputs: [ReviewCommentSource: DiffCommentInput] = [:]

    init(
        document: OpenDocument, documents: OpenDocuments, settings: AppSettings,
        lineOperator: (any DiffLineOperating)? = nil, prompter: any ChangesPrompting = ChangesAlert(),
        reviewComments: ReviewComments? = nil, commentPrompter: any ReviewCommentPrompting = ReviewCommentAlert()
    ) {
        precondition(document.diff != nil, "差分のタブでない")
        self.document = document
        self.documents = documents
        self.settings = settings
        self.lineOperator = lineOperator
        self.prompter = prompter
        self.reviewComments = reviewComments
        self.commentPrompter = commentPrompter
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observationTask?.cancel()
        settingsObservationTask?.cancel()
        commentsObservationTask?.cancel()
        commentDeletionTask?.cancel()
    }

    private var diff: DiffDocument {
        document.diff!
    }

    override func loadView() {
        for comparison in DiffComparison.allCases {
            comparisonPopUp.addItem(withTitle: DiffTabPresentation.title(of: comparison))
        }
        comparisonPopUp.controlSize = .small
        comparisonPopUp.font = .preferredFont(forTextStyle: .subheadline)
        comparisonPopUp.target = self
        comparisonPopUp.action = #selector(comparisonChanged(_:))
        comparisonPopUp.setAccessibilityLabel(DiffTabPresentation.comparisonLabel)
        comparisonPopUp.setAccessibilityIdentifier(Self.comparisonAccessibilityIdentifier)
        comparisonPopUp.toolTip = DiffTabPresentation.comparisonLabel
        diskComparisonTitleField.font = .preferredFont(forTextStyle: .subheadline)
        diskComparisonTitleField.textColor = .secondaryLabelColor
        diskComparisonTitleField.setAccessibilityIdentifier(Self.diskComparisonTitleAccessibilityIdentifier)

        proposalTitleField.font = .preferredFont(forTextStyle: .subheadline)
        proposalTitleField.textColor = .secondaryLabelColor
        proposalTitleField.setAccessibilityIdentifier(Self.proposalTitleAccessibilityIdentifier)
        let proposalButtons: [(NSButton, String)] = [
            (editAndApproveButton, Self.proposalEditAndApproveAccessibilityIdentifier),
            (denyProposalButton, Self.proposalDenyAccessibilityIdentifier),
            (approveProposalButton, Self.proposalApproveAccessibilityIdentifier),
        ]
        for (button, identifier) in proposalButtons {
            button.bezelStyle = .push
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.setAccessibilityIdentifier(identifier)
        }

        let header = NSStackView()
        switch document.kind {
        case .diskComparison:
            header.addView(diskComparisonTitleField, in: .leading)
        case .proposal:
            header.addView(proposalTitleField, in: .leading)
            for (button, _) in proposalButtons {
                header.addView(button, in: .trailing)
            }
        case .turnChange:
            turnChangeTitleField.font = .preferredFont(forTextStyle: .subheadline)
            turnChangeTitleField.textColor = .secondaryLabelColor
            turnChangeTitleField.setAccessibilityIdentifier(Self.turnChangeTitleAccessibilityIdentifier)
            header.addView(turnChangeTitleField, in: .leading)
            openUnstagedDiffButton.bezelStyle = .push
            openUnstagedDiffButton.controlSize = .small
            openUnstagedDiffButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            openUnstagedDiffButton.setAccessibilityIdentifier(Self.openUnstagedDiffAccessibilityIdentifier)
            openUnstagedDiffButton.isHidden = true
            header.addView(openUnstagedDiffButton, in: .trailing)
        case .file, .diff:
            header.addView(comparisonPopUp, in: .leading)
        }
        header.orientation = .horizontal
        header.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        header.alignment = .centerY
        let separator = NSBox()
        separator.boxType = .separator

        for stack in [bannerStack, notesStack] {
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 0
        }
        notesStack.spacing = 2
        notesStack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)

        let column = NSStackView(views: [header, separator, bannerStack, notesStack, contentContainer])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.setHuggingPriority(.defaultLow, for: .vertical)
        for view in [header, separator, bannerStack, notesStack, contentContainer] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        contentContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        contentContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        column.translatesAutoresizingMaskIntoConstraints = false

        let view = NSView()
        view.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: view.topAnchor),
            column.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            column.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applyModelChanges()
        observe()
        observeSettings()
        observeComments()
    }

    func stopBackgroundWork() {
        observationTask?.cancel()
        observationTask = nil
        settingsObservationTask?.cancel()
        settingsObservationTask = nil
        commentsObservationTask?.cancel()
        commentsObservationTask = nil
    }

    /// 文脈行数と行内差分の粒度（T52。SET-04）と折り返し（T79。SET-03、DF-20）の設定を、開いている差分ビューに当てる（設計書 8.2）。
    /// 既定のレイアウトは差分ビューを作るときだけ読む（開いている差分ビューのレイアウトは変えない）
    private func observeSettings() {
        let settings = settings
        settingsObservationTask = Task { [weak self] in
            for await _ in Observations({ (settings.diffContextLines, settings.inlineDiffGranularity, settings.wrapsLines) }) {
                guard let self else { return }
                self.applyDiffSettings()
            }
        }
    }

    /// 設定の文脈行数、行内差分の粒度、折り返しを差分ビューに当てる（購読から。テストからも呼ぶ）。
    /// 折り返しは、表示メニューで切り替えた差分ビューには当たらない
    func applyDiffSettings() {
        guard let diffViewController else { return }
        diffViewController.contextLineCount = settings.diffContextLines
        diffViewController.inlineGranularity = settings.inlineDiffGranularity
        diffViewController.settingsWrapsLines = settings.wrapsLines
    }

    private func observe() {
        let document = document
        let documents = documents
        observationTask = Task { [weak self] in
            for await _ in Observations({ () -> Int in
                _ = document.path
                if let diff = document.diff {
                    _ = diff.comparison
                    _ = diff.content
                }
                _ = Self.editorDocument(of: document, in: documents)?.hasUnsavedChanges
                return 0
            }) {
                guard let self else { return }
                self.applyModelChanges()
            }
        }
    }

    // MARK: - モデルを写す

    /// 比較対象、バナー、注記、中身をモデルに合わせる（購読から。テストからも呼ぶ）
    func applyModelChanges() {
        guard isViewLoaded else { return }
        let comparison = diff.comparison
        if let comparison {
            comparisonPopUp.selectItem(at: DiffComparison.allCases.firstIndex(of: comparison) ?? 0)
        }
        updateUnsavedBanner(comparison: comparison)
        // 比較を切り替えたら、差分を計算し直す前に書いている途中の入力を元の比較に預ける（T71）
        updateComments()
        // 計算し直している間（`.loaded` のまま）も、届くまでは前の注記を出す
        if let content = diff.loadedContent {
            updateNotes(content.notes)
        } else if case .failed = diff.content {
            updateNotes([])
        }
        switch currentDisplay {
        case .loading:
            showLoading()
        case .diff(let content):
            showDiff(content)
        case .notice(let notice):
            showNotice(notice)
        }
    }

    /// 今の中身から出すもの
    private var currentDisplay: DiffTabPresentation.Display {
        DiffTabPresentation.display(of: diff.content, title: document.displayPath, kind: document.kind)
    }

    /// 同じファイルのエディタのタブ。ワークスペースの外の差分のタブ（T55）にはない
    static func editorDocument(of document: OpenDocument, in documents: OpenDocuments) -> OpenDocument? {
        document.outsideWorkspacePath == nil ? documents.document(at: document.path) : nil
    }

    private func updateUnsavedBanner(comparison: DiffComparison?) {
        let shows = DiffTabPresentation.showsUnsavedBanner(
            comparison: comparison,
            editorHasUnsavedChanges: Self.editorDocument(of: document, in: documents)?.hasUnsavedChanges ?? false
        )
        if shows, unsavedBanner == nil {
            let banner = EditorBannerView(
                kind: .unsavedChangesInDiff, style: .information, message: DiffTabPresentation.unsavedChangesMessage,
                actions: [
                    // 「比較する」（T51。DF-19 の未保存のバッファ対ディスク）
                    EditorBannerView.Action(title: DiffTabPresentation.compareTitle, handler: { [weak self] in self?.compareWithDisk() })
                ],
                onClose: nil
            )
            bannerStack.addArrangedSubview(banner)
            banner.widthAnchor.constraint(equalTo: bannerStack.widthAnchor).isActive = true
            unsavedBanner = banner
            NSAccessibility.post(element: banner, notification: .layoutChanged)
        } else if !shows, let banner = unsavedBanner {
            banner.removeFromSuperview()
            unsavedBanner = nil
        }
    }

    /// 未保存の変更のバナーの「比較する」。同じパスのエディタのタブの、ディスクとの比較のタブを開く（T51）
    func compareWithDisk() {
        guard let editor = Self.editorDocument(of: document, in: documents) else {
            NSSound.beep()
            return
        }
        documents.openDiskComparison(for: editor)
    }

    /// 注記の文。テストで読む
    private(set) var noteTexts: [String] = []

    private func updateNotes(_ notes: [DiffNote]) {
        if document.kind == .turnChange {
            openUnstagedDiffButton.isHidden = !notes.contains(.reviewUnavailable)
        }
        let texts = notes.map(DiffTabPresentation.text(of:))
        guard texts != noteTexts else { return }
        noteTexts = texts
        for view in notesStack.arrangedSubviews {
            view.removeFromSuperview()
        }
        for text in texts {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.textColor = .secondaryLabelColor
            label.isSelectable = true
            notesStack.addArrangedSubview(label)
        }
        notesStack.edgeInsets.top = texts.isEmpty ? 0 : 4
        notesStack.edgeInsets.bottom = texts.isEmpty ? 0 : 4
    }

    private func setContent(_ content: NSView) {
        guard content.superview !== contentContainer else { return }
        for subview in contentContainer.subviews {
            subview.removeFromSuperview()
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            content.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    private func showLoading() {
        if let loadingView, loadingView.superview === contentContainer { return }
        let loading = DocumentLoadingView()
        loadingView = loading
        setContent(loading)
    }

    private func showDiff(_ content: DiffViewContent) {
        loadingView = nil
        noticeView = nil
        // 名前の変更（`OpenDocuments.relocate(for:)`）で拡張子が変わったら、言語を決め直す
        let language = LanguageRegistry.language(forFileName: document.name)
        if let diffViewController {
            diffViewController.language = language
            if appliedDiff != content.diff {
                diffViewController.update(content: content)
            }
            setContent(diffViewController.view)
        } else {
            let controller = DiffViewController(
                content: content,
                layout: settings.diffLayout,
                context: settings.diffContextLines,
                style: EditorTextStyle(settings: settings.editorSnapshot),
                wrapsLines: settings.wrapsLines,
                language: language,
                inlineOptions: InlineDiffOptions(granularity: settings.inlineDiffGranularity)
            )
            controller.lineOperationDelegate = self
            controller.commentDelegate = self
            addChild(controller)
            diffViewController = controller
            setContent(controller.view)
        }
        appliedDiff = content.diff
        appliedEditBasis = diff.loadedContent?.editBasis
        updateLineOperations()
        updateComments()
        if let landing = pendingLanding {
            pendingLanding = nil
            diffViewController?.revealChange(landing)
        }
        finishCommentRevealIfReady()
    }

    private func showNotice(_ notice: DiffTabPresentation.Notice) {
        loadingView = nil
        pendingLanding = nil
        finishCommentRevealIfReady()
        appliedEditBasis = nil
        if let noticeView, noticeView.notice == notice, noticeView.superview === contentContainer { return }
        let view = DiffNoticeView(notice: notice) { [weak self] in
            guard let self else { return }
            self.documents.showLargeDiff(self.document)
        }
        noticeView = view
        setContent(view)
    }

    // MARK: - 変更の移動（T45。DF-06）

    /// 差分を出していれば、その差分ビュー（案内や読み込み中なら nil）
    var visibleDiffViewController: DiffViewController? {
        guard let diffViewController, isViewLoaded, diffViewController.view.superview === contentContainer else { return nil }
        return diffViewController
    }

    /// 読み込み中か（次・前の変更でファイルを移らない）
    private var isLoading: Bool {
        if case .loading = currentDisplay { true } else { false }
    }

    /// ファイルの中で次・前の変更へ移れるか。読み込み中は nil
    func canMoveToChange(_ direction: DiffNavigationDirection) -> Bool? {
        guard !isLoading else { return nil }
        return visibleDiffViewController?.changeTarget(direction) != nil
    }

    /// ファイルの中で次・前の変更へ移る。読み込み中は nil（何もしない）、ファイルの端か差分を出していなければ false
    func moveToChange(_ direction: DiffNavigationDirection) -> Bool? {
        guard !isLoading else { return nil }
        return visibleDiffViewController?.moveToChange(direction) ?? false
    }

    /// 最初か最後の変更を見せる。差分をまだ出していなければ、出したときに見せる（案内を出したら捨てる）
    func revealChange(_ landing: DiffViewController.ChangeLanding) {
        switch currentDisplay {
        case .diff(let content) where content.diff == appliedDiff && visibleDiffViewController != nil:
            pendingLanding = nil
            visibleDiffViewController?.revealChange(landing)
        case .diff, .loading:
            pendingLanding = landing
        case .notice:
            pendingLanding = nil
        }
    }

    // MARK: - 操作

    @objc func comparisonChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard DiffComparison.allCases.indices.contains(index) else { return }
        documents.setComparison(DiffComparison.allCases[index], of: document)
    }

    /// フォーカスがタブの外にあっても、表示メニューとツールバーの切り替えを差分ビューに届ける（受け手はウィンドウから渡す）
    @objc func toggleDiffLayout(_ sender: Any?) {
        diffViewController?.toggleDiffLayout(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // 比較対象のポップアップは target をこのオブジェクトにしているので、ポップアップの項目もここで検証される。
        // 項目はいつでも選べる（ここで false を返すと、すべて無効になって選べない）
        if menuItem.menu === comparisonPopUp.menu { return true }
        if let operation = Self.lineOperation(forAction: menuItem.action) {
            return canPerform(operation) && visibleDiffViewController?.selectedLineSelection != nil
        }
        guard menuItem.action == #selector(toggleDiffLayout(_:)) else { return false }
        guard let diffViewController else {
            menuItem.title = DiffPresentation.toggleLayoutTitle(current: .sideBySide)
            return false
        }
        return diffViewController.validateMenuItem(menuItem)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard item.action == #selector(toggleDiffLayout(_:)), let diffViewController else { return false }
        return diffViewController.validateToolbarItem(item)
    }
}

// MARK: - 選んだ変更の操作（T46。設計書 8.2 の「ステージ、アンステージ、破棄」。仕様 DF-15、GIT-03、NFR-06）

extension DiffTabViewController: DiffLineOperationDelegate {
    /// ソース管理 > ステージ（差分の表にフォーカスがあるとき。選んだ行に対して働く）
    @objc func stageSelectedChanges(_ sender: Any?) {
        performOnSelectedRows(.stage)
    }

    /// ソース管理 > アンステージ
    @objc func unstageSelectedChanges(_ sender: Any?) {
        performOnSelectedRows(.unstage)
    }

    /// ソース管理 > 変更内容を破棄…（確認つき）
    @objc func discardSelectedChanges(_ sender: Any?) {
        performOnSelectedRows(.discard)
    }

    /// メニューのセレクタに当たる操作
    static func lineOperation(forAction action: Selector?) -> DiffLineOperation? {
        switch action {
        case #selector(stageSelectedChanges(_:)): .stage
        case #selector(unstageSelectedChanges(_:)): .unstage
        case #selector(discardSelectedChanges(_:)): .discard
        default: nil
        }
    }

    private func performOnSelectedRows(_ operation: DiffLineOperation) {
        guard let selection = visibleDiffViewController?.selectedLineSelection, canPerform(operation) else {
            NSSound.beep()
            return
        }
        perform(operation, selection: selection)
    }

    /// 今その操作を始められるか。受け手と前提があり、比較対象で使え、差分を出していて、ほかの操作が動いていない
    func canPerform(_ operation: DiffLineOperation) -> Bool {
        guard lineOperator != nil, operationTask == nil, visibleDiffViewController != nil,
              let basis = appliedEditBasis
        else { return false }
        return basis.operations.contains(operation)
    }

    func diffView(_ controller: DiffViewController, canPerform operation: DiffLineOperation) -> Bool {
        canPerform(operation)
    }

    func diffView(_ controller: DiffViewController, perform operation: DiffLineOperation, selection: IndexEdit.Selection) {
        perform(operation, selection: selection)
    }

    /// 差分ビューのボタンとメニューに、出す操作と押せるかを写す。ターンの差分（T73）は採否の題にし、読み替えられないときは
    /// ボタンを無効にして出す（注記と「未ステージの差分を開く」で案内する）
    func updateLineOperations() {
        let style: DiffLineOperationStyle = document.kind == .turnChange ? .review : .git
        if lineOperator != nil, let basis = appliedEditBasis {
            diffViewController?.setLineOperations(basis.operations, enabled: operationTask == nil, style: style)
        } else if lineOperator != nil, document.kind == .turnChange, diff.loadedContent?.notes.contains(.reviewUnavailable) == true {
            let operations: [DiffLineOperation] = document.outsideWorkspacePath == nil ? [.stage, .discard] : [.stage]
            diffViewController?.setLineOperations(operations, enabled: false, style: style)
        } else {
            diffViewController?.setLineOperations([], enabled: operationTask == nil, style: style)
        }
    }

    /// 「未ステージの差分を開く」（T73）。同じファイルの Git の差分のタブを、作業ツリー対インデックスでプレビューとして開く
    @objc func openUnstagedDiff(_ sender: Any?) {
        let location: DiffTabLocation = document.outsideWorkspacePath.map(DiffTabLocation.outsideWorkspace) ?? .workspace(document.path)
        documents.openDiff(location, comparison: .workingTreeToIndex, presentation: .preview)
    }

    /// 操作を始める。破棄は確認を経る。計算した後に変わっていたら、計算し直して知らせる
    func perform(_ operation: DiffLineOperation, selection: IndexEdit.Selection) {
        guard canPerform(operation), let lineOperator, let basis = appliedEditBasis, let diff = appliedDiff else { return }
        let window = view.window
        let prompter = prompter
        let order = settings.lineStagingOrder
        // 破棄の確認は設定で切れる（SET-05、K7。T52）
        let hasUnsavedChanges = Self.editorDocument(of: document, in: documents)?.hasUnsavedChanges ?? false
        let confirmation: ChangesPresentation.DiscardConfirmation? = if operation == .discard && settings.confirmsDiscardingChanges {
            // ターンの差分（T73）は差し戻しの文言にする
            document.kind == .turnChange
                ? DiffLineOperationPresentation.revertConfirmation(fileName: document.name, hasUnsavedChanges: hasUnsavedChanges)
                : DiffLineOperationPresentation.discardConfirmation(fileName: document.name, hasUnsavedChanges: hasUnsavedChanges)
        } else {
            nil
        }
        operationTask = Task { [weak self] in
            defer {
                self?.operationTask = nil
                self?.updateLineOperations()
            }
            if let confirmation {
                guard let window, await prompter.confirmDiscard(confirmation, on: window) else { return }
            }
            do {
                let snapshot = try await lineOperator.apply(operation, to: diff, basis: basis, selection: selection, order: order)
                if let window, let notice = ChangesPresentation.snapshotExclusionNotice(for: snapshot) {
                    await prompter.inform(notice, on: window)
                }
            } catch {
                await self?.report(error)
            }
        }
        updateLineOperations()
    }

    private func report(_ error: any Error) async {
        guard DiffLineOperationPresentation.isStaleDiffError(error) else {
            ErrorPresenter().present(error, for: view.window)
            return
        }
        documents.reloadDiff(document)
        if let window = view.window {
            await prompter.inform(DiffLineOperationPresentation.staleDiffNotice, on: window)
        }
    }
}

/// 差分を出さないときの案内（DF-17。バイナリ、巨大ファイル、サブモジュール、変更なし、計算できない）
final class DiffNoticeView: NSView {
    static let accessibilityIdentifierValue = "diff-notice"

    let notice: DiffTabPresentation.Notice
    let titleField: NSTextField
    let messageField: NSTextField
    /// 「差分を表示」。ボタンのない案内では nil
    let actionButton: NSButton?
    private let action: @MainActor () -> Void

    init(notice: DiffTabPresentation.Notice, action: @escaping @MainActor () -> Void) {
        self.notice = notice
        self.action = action
        titleField = NSTextField(wrappingLabelWithString: notice.title)
        messageField = NSTextField(wrappingLabelWithString: notice.message)
        actionButton = notice.actionTitle.map { NSButton(title: $0, target: nil, action: nil) }
        super.init(frame: .zero)

        titleField.font = .preferredFont(forTextStyle: .title3)
        titleField.alignment = .center
        titleField.isSelectable = true
        messageField.font = .preferredFont(forTextStyle: .body)
        messageField.textColor = .secondaryLabelColor
        messageField.alignment = .center
        messageField.isSelectable = true
        var views: [NSView] = [titleField, messageField]
        if let actionButton {
            actionButton.target = self
            actionButton.action = #selector(actionButtonPressed(_:))
            views.append(actionButton)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            messageField.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(notice.title)
        setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func actionButtonPressed(_ sender: NSButton) {
        action()
    }
}

// MARK: - レビューコメント（T71。設計書 2.5 の「レビューコメント」、8.2 の「コメントの行」。仕様 RV-02、DF-16）

extension DiffTabViewController: DiffCommentDelegate {
    func diffViewDidEditComment(_ controller: DiffViewController) {
        documents.pin(document)
    }

    /// このタブの比較。コメントを付けられないタブ（編集の提案）と、下書きを持たないタブは nil
    var commentSource: ReviewCommentSource? {
        reviewComments == nil ? nil : ReviewCommentSource.of(document)
    }

    /// 下書きの変化を差分ビューに写す
    fileprivate func observeComments() {
        guard let reviewComments else { return }
        commentsObservationTask = Task { [weak self] in
            for await _ in Observations({ reviewComments.drafts }) {
                guard let self else { return }
                self.updateComments()
            }
        }
    }

    /// 同じ比較のコメントを差分ビューに渡す（購読から。テストからも呼ぶ）
    func updateComments() {
        guard let diffViewController else { return }
        let source = commentSource
        // 比較が変わったら、書いている途中の入力を元の比較のものとして預け、新しい比較の入力を戻す（別の比較に付けない）
        let switched = source != appliedCommentSource
        if switched {
            let input = diffViewController.takeCommentInput()
            if let previous = appliedCommentSource, !input.isEmpty {
                stashedCommentInputs[previous] = input
            }
            appliedCommentSource = source
        }
        diffViewController.commentsEnabled = source != nil
        guard let source, case .diff(let content) = currentDisplay else { return }
        let drafts = reviewComments?.drafts.filter { comment in
            comment.source == source || (alternateCommentSources[comment.id] == source && content.matchesExcerpt(of: comment))
        } ?? []
        diffViewController.setComments(drafts.map {
            DiffCommentItem(id: $0.id.rawValue, side: $0.side, lines: $0.lines, body: $0.body)
        })
        if let input = stashedCommentInputs.removeValue(forKey: source) {
            diffViewController.restoreCommentInput(input)
        }
    }

    /// コメントの行を見せる（下書きの一覧の「開く」から）。差分をまだ出していなければ、出したときに見せる
    func revealComment(_ id: ReviewCommentID, showExcerpt: @escaping (ReviewComment) -> Void) {
        pendingCommentReveal = CommentReveal(id: id, source: commentSource, showExcerpt: showExcerpt)
        loadViewIfNeeded()
        applyModelChanges()
    }

    private func finishCommentRevealIfReady() {
        guard let request = pendingCommentReveal else { return }
        if case .loading = currentDisplay { return }
        pendingCommentReveal = nil
        guard documents.selected === document, request.source == commentSource,
              let comment = reviewComments?.comment(request.id) else { return }
        guard case .diff(let content) = currentDisplay, content.matchesExcerpt(of: comment),
              let diffViewController else {
            request.showExcerpt(comment)
            return
        }
        if let source = request.source, comment.source != source {
            alternateCommentSources[comment.id] = source
        }
        updateComments()
        diffViewController.revealComment(comment.id.rawValue)
    }

    func diffView(_ controller: DiffViewController, addCommentOn side: DiffSide, lines: ClosedRange<Int>, body: String) -> Bool {
        // 差分ビューに出している比較と違えば足さない（切り替えの途中に、別の比較に付けない）
        guard let reviewComments, let source = commentSource, source == appliedCommentSource else { return false }
        let text = side == .old ? controller.content.oldLines : controller.content.newLines
        let excerpt = lines.compactMap { text.indices.contains($0) ? text[$0] : nil }
        guard reviewComments.add(source: source, side: side, lines: lines, excerpt: excerpt, body: body) != nil else { return false }
        updateComments()
        return true
    }

    func diffView(_ controller: DiffViewController, updateComment id: Int, body: String) -> Bool {
        guard let reviewComments, reviewComments.update(ReviewCommentID(rawValue: id), body: body) else { return false }
        updateComments()
        return true
    }

    func diffView(_ controller: DiffViewController, deleteComment id: Int) {
        guard let reviewComments, commentDeletionTask == nil, let window = view.window else {
            NSSound.beep()
            return
        }
        let prompter = commentPrompter
        commentDeletionTask = Task { [weak self] in
            defer { self?.commentDeletionTask = nil }
            guard await prompter.confirmDeleteComment(on: window) else { return }
            reviewComments.remove(ReviewCommentID(rawValue: id))
            self?.updateComments()
        }
    }
}
