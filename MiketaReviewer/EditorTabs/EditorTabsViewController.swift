import AppKit
import WorkspaceKit

/// 中央のタブ（設計書 2.3）。上にタブバー（`EditorTabBarView`）、下に `NSTabViewController` を持つ。
///
/// モデル（`documents`）が正本で、タブバーと `NSTabViewController` はどちらもモデルの並びと選択を写す（設計書 2.4）。
/// タブバーのクリックとダブルクリックはモデルの `select`・`pin` を呼ぶだけで、ビューを直接変えない。
/// `NSTabViewController` の項目は文書ごとの `DocumentViewController`（差分のタブは `DiffTabViewController`。T43）で、
/// 文書の同一性で突き合わせて挿入と削除だけを行う（選択を変えても作り直さない）。項目のビューは選ばれたときに作られる。
final class EditorTabsViewController: NSViewController {
    let documents: OpenDocuments
    let settings: AppSettings
    let locator: WorkspaceFileLocator
    let commands: FileCommandEnvironment

    let tabBar: EditorTabBarView
    let tabViewController = NSTabViewController()
    /// タブがあるかが変わった（中央の領域の中身を切り替える）
    var onHasTabsChange: (@MainActor (Bool) -> Void)?
    /// タブの閉じるボタンかカスタムアクション、バナーの「タブを閉じる」で閉じようとした。ウィンドウのコントローラの閉じる流れ
    /// （未保存の確認）に渡す（T12、T13）
    var onCloseRequest: (@MainActor (OpenDocument) -> Void)?
    /// 自動保存の失敗のバナーの「保存」。ウィンドウのコントローラの保存（表せない文字の確認、失敗のシート）に渡す（T13）
    var onSaveRequest: (@MainActor (OpenDocument) -> Void)?
    /// ディスク上にないバナーの「保存して作り直す」。ウィンドウのコントローラに渡す（T13）
    var onRecreateRequest: (@MainActor (OpenDocument) -> Void)?
    /// 差分のタブの選んだ変更の操作の受け手（T46。ウィンドウのコントローラがリポジトリのモデルを渡す）。nil なら操作を出さない
    var diffLineOperator: (any DiffLineOperating)?
    /// エディタのガターの変更マーカーの相手の口（T50。`RepositoryModel`）。nil なら印を出さない
    var changeMarkerBaseProvider: (any ChangeMarkerBaseProviding)?
    /// 差分のタブの破棄の確認と知らせ（テストで差し替える）
    var diffPrompter: any ChangesPrompting = ChangesAlert()
    /// レビューコメントの下書き（T71。ウィンドウのコントローラがセッションのものを渡す）。nil ならコメントを付けない
    var reviewComments: ReviewComments?
    var workspacePrefix: @MainActor () -> [String] = { [] }
    /// コメントを消す確認（テストで差し替える）
    var reviewCommentPrompter: any ReviewCommentPrompting = ReviewCommentAlert()

    /// タブごとの中身（タブの並び順）
    private(set) var tabContents: [any EditorTabContent] = []
    /// 文書ごとのエディタの画面（タブの並び順。差分のタブを除く）
    var documentViewControllers: [DocumentViewController] {
        tabContents.compactMap { $0 as? DocumentViewController }
    }
    private let iconProvider = FileTreeIconProvider()
    private var observationTask: Task<Void, Never>?
    /// 最後に知らせた「タブがあるか」
    private var hadTabs: Bool?
    /// 処理したエディタへのフォーカスの求め（`OpenDocuments.editorFocusRequest`）の番号
    private var handledFocusSerial: UInt64 = 0

    init(documents: OpenDocuments, settings: AppSettings, locator: WorkspaceFileLocator, commands: FileCommandEnvironment) {
        self.documents = documents
        self.settings = settings
        self.locator = locator
        self.commands = commands
        tabBar = EditorTabBarView(iconProvider: iconProvider)
        super.init(nibName: nil, bundle: nil)
        tabViewController.tabStyle = .unspecified
        tabViewController.transitionOptions = []
        tabViewController.canPropagateSelectedChildViewControllerTitle = false
        tabBar.onSelect = { [weak self] id in
            guard let self, let document = self.document(for: id) else { return }
            self.documents.select(document)
        }
        tabBar.onPin = { [weak self] id in
            guard let self, let document = self.document(for: id) else { return }
            self.documents.select(document)
            self.documents.pin(document)
        }
        tabBar.onClose = { [weak self] id in
            guard let self, let document = self.document(for: id) else { return }
            self.onCloseRequest?(document)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observationTask?.cancel()
    }

    override func loadView() {
        let view = NSView()
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tabBar)
        addChild(tabViewController)
        let content = tabViewController.view
        content.translatesAutoresizingMaskIntoConstraints = false
        // 中身のないタブビュー自身はアクセシビリティの要素にしない（タブの役割はタブバーが持つ）
        tabViewController.tabView.setAccessibilityElement(false)
        view.addSubview(content)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.view = view
    }

    // MARK: - モデルの購読（設計書 2.4）

    /// モデルの並び、選択、各文書のパス、プレビューかどうか、未保存か、ディスク上にあるかを購読する。ビューを読む前から始める
    /// （タブがないときは中央の領域に載っていないので）
    func startObserving() {
        guard observationTask == nil else { return }
        applyModelChanges()
        let documents = documents
        observationTask = Task { [weak self] in
            for await _ in Observations({ () -> Int in
                for document in documents.documents {
                    _ = document.path
                    _ = document.isPreview
                    _ = document.hasUnsavedChanges
                    _ = document.diskStatus
                }
                _ = documents.selected
                _ = documents.editorFocusRequest?.serial
                return documents.documents.count
            }) {
                guard let self else { return }
                self.applyModelChanges()
            }
        }
    }

    func stopObserving() {
        observationTask?.cancel()
        observationTask = nil
    }

    /// モデルの今の並びと選択を、タブバーと `NSTabViewController` に写す（購読から。テストからも呼ぶ）
    func applyModelChanges() {
        let models = documents.documents
        let hasTabs = !models.isEmpty
        if hasTabs != hadTabs {
            hadTabs = hasTabs
            onHasTabsChange?(hasTabs)
        }

        // 閉じた文書の項目を外す
        let ids = Set(models.map(ObjectIdentifier.init))
        for controller in tabContents where !ids.contains(ObjectIdentifier(controller.document)) {
            controller.stopBackgroundWork()
            if let item = tabViewController.tabViewItem(for: controller) {
                tabViewController.removeTabViewItem(item)
            }
        }
        var existing = Dictionary(uniqueKeysWithValues: tabContents
            .filter { ids.contains(ObjectIdentifier($0.document)) }
            .map { (ObjectIdentifier($0.document), $0) })

        // モデルの並びに合わせて、足りない項目を入れ、位置の違う項目を入れ直す
        var controllers: [any EditorTabContent] = []
        for (index, document) in models.enumerated() {
            let controller = existing.removeValue(forKey: ObjectIdentifier(document)) ?? makeTabContent(for: document)
            let items = tabViewController.tabViewItems
            if index < items.count, items[index].viewController === controller {
                // そのまま
            } else {
                if let item = tabViewController.tabViewItem(for: controller) {
                    tabViewController.removeTabViewItem(item)
                }
                let item = NSTabViewItem(viewController: controller)
                tabViewController.insertTabViewItem(item, at: index)
            }
            controllers.append(controller)
        }
        tabContents = controllers

        if let selected = documents.selected, let index = models.firstIndex(where: { $0 === selected }),
           tabViewController.selectedTabViewItemIndex != index {
            tabViewController.selectedTabViewItemIndex = index
        }

        let prefix = workspacePrefix()
        let paths = models.map { document in
            document.outsideWorkspacePath.map { ReviewPrompt.path(of: .outsideWorkspace($0), workspacePrefix: prefix) } ?? document.displayPath
        }
        let names = FileDisplayNames.names(for: paths)
        tabBar.update(
            items: zip(models, paths).map { document, path in
                EditorTabBarItem(
                    id: ObjectIdentifier(document),
                    name: names[path] ?? document.name,
                    relativePath: document.displayPath,
                    isPreview: document.isPreview,
                    isEdited: document.hasUnsavedChanges,
                    isMissingOnDisk: document.diskStatus == .missing,
                    isDiff: document.kind.showsDiff,
                    isDiskComparison: document.kind == .diskComparison,
                    isProposal: document.kind == .proposal,
                    isOutsideWorkspace: document.outsideWorkspacePath != nil,
                    turnChangeScope: document.turnChange?.scope
                )
            },
            selectedID: documents.selected.map(ObjectIdentifier.init)
        )
        applyFocusRequest()
    }

    /// クイックオープンと会話のファイルの参照（T65。行を指定する）から開いたタブのエディタへフォーカスを移す（T20、設計書 2.5）。
    /// エディタがまだなければ（読み込み中、ビューを作る前）、出したときに移す
    private func applyFocusRequest() {
        guard let request = documents.editorFocusRequest, request.serial != handledFocusSerial else { return }
        handledFocusSerial = request.serial
        documentViewController(for: request.document)?.focusContentWhenReady(line: request.line, column: request.column)
    }

    private func makeTabContent(for document: OpenDocument) -> any EditorTabContent {
        if document.kind.showsDiff {
            // ディスクとの比較のタブ（T51）と編集の提案のタブ（T68）は読み取り専用で、選んだ変更の操作を出さない。
            // ターンの差分のタブ（T70）は採否（T73）を出す
            let operates = document.kind == .diff || document.kind == .turnChange
            return DiffTabViewController(
                document: document, documents: documents, settings: settings,
                lineOperator: operates ? diffLineOperator : nil, prompter: diffPrompter,
                reviewComments: reviewComments, commentPrompter: reviewCommentPrompter
            )
        }
        let controller = DocumentViewController(
            document: document,
            documents: documents,
            settings: settings,
            locator: locator,
            commands: commands,
            iconProvider: iconProvider,
            changeMarkerBaseProvider: changeMarkerBaseProvider,
            reviewComments: reviewComments,
            reviewCommentPrompter: reviewCommentPrompter
        )
        // バナーの操作のうち、ウィンドウの流れ（確認、シート）を通すもの（設計書 2.2）
        controller.onCloseRequest = { [weak self] document in self?.onCloseRequest?(document) }
        controller.onSaveRequest = { [weak self] document in self?.onSaveRequest?(document) }
        controller.onRecreateRequest = { [weak self] document in self?.onRecreateRequest?(document) }
        return controller
    }

    private func document(for id: ObjectIdentifier) -> OpenDocument? {
        documents.documents.first { ObjectIdentifier($0) == id }
    }

    // MARK: - 選択中のタブ

    /// 選択中のタブのエディタの画面（T19 の行へ移動などが使う）
    var selectedDocumentViewController: DocumentViewController? {
        guard let selected = documents.selected else { return nil }
        return documentViewControllers.first { $0.document === selected }
    }

    /// 文書のエディタの画面
    func documentViewController(for document: OpenDocument) -> DocumentViewController? {
        documentViewControllers.first { $0.document === document }
    }

    /// 選択中の差分のタブ（T43）
    var selectedDiffTabViewController: DiffTabViewController? {
        guard let selected = documents.selected else { return nil }
        return diffTabViewController(for: selected)
    }

    /// 文書の差分のタブ（T45）
    func diffTabViewController(for document: OpenDocument) -> DiffTabViewController? {
        tabContents.first { $0.document === document } as? DiffTabViewController
    }
}
