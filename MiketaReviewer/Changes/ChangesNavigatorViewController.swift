import AppKit
import GitKit
import WorkspaceKit
import os

/// 「変更」ナビゲータの中身（T40。設計書 2.3。仕様 GIT-01〜GIT-03、GIT-10、WS-06、WS-07、NFR-06、NFR-09）。
///
/// リポジトリの状態（`RepositoryModel.state`）を購読し、読み込み済みなら変更の一覧（`NSOutlineView`）を、
/// それ以外なら状態ごとの表示（制限モード、リポジトリでない、git が使えない、読み込み中）を出す。
/// ステージ、アンステージ、変更の破棄はファイル単位で、レスポンダチェーンで受ける（「ソース管理」のメニューとコンテキストメニュー）。
/// 読み込み済みのときは、下部にコミットの入力欄（`CommitViewController`。T47）を出す
final class ChangesNavigatorViewController: NSViewController {
    /// UI テストで探すための識別子（NFR-09）
    static let outlineAccessibilityIdentifier = "changes-list"
    static let placeholderAccessibilityIdentifier = "changes-placeholder"
    static let trustButtonAccessibilityIdentifier = "changes-trust"
    static let createRepositoryButtonAccessibilityIdentifier = "changes-create-repository"

    let session: WorkspaceSession
    let outlineView = NSOutlineView()

    private let locator: WorkspaceFileLocator
    private let commands: FileCommandEnvironment
    private let settings: AppSettings
    private let prompter: any ChangesPrompting
    private let iconProvider = FileTreeIconProvider()
    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.changes")

    private let scrollView = NSScrollView()
    private let placeholderView = ChangesPlaceholderView()
    private let footerLabel = NSTextField(labelWithString: "")
    /// コミットの入力欄（T47）。書きかけのメッセージは、このビューコントローラ（ウィンドウ）の寿命の間だけ持つ
    let commitController: CommitViewController
    /// 入力欄を出しているときと隠しているときの、読み直しの失敗の 1 行の下端の制約
    private var footerAboveCommit: NSLayoutConstraint!
    private var footerAtBottom: NSLayoutConstraint!
    /// 表示している中身
    private(set) var content: Content = .placeholder(ChangesPresentation.placeholder(for: .unchecked)!)
    private var groupNodes: [GroupNode] = []
    private var observation: Task<Void, Never>?
    /// 実行中の操作（同時に 2 つ始めない）
    private(set) var operationTask: Task<Void, Never>? {
        didSet { commitController.updateControls() }
    }

    /// ナビゲータに出す中身
    nonisolated enum Content: Equatable, Sendable {
        case placeholder(ChangesPresentation.Placeholder)
        case list(ChangeList, refreshFailed: Bool)
    }

    /// リポジトリの状態から中身を作る
    static func content(of repository: RepositoryModel) -> Content {
        switch repository.state {
        case .loaded(let snapshot):
            .list(ChangeList(status: snapshot.status, mapping: snapshot.mapping), refreshFailed: repository.lastRefreshError != nil)
        case let state:
            .placeholder(ChangesPresentation.placeholder(for: state)!)
        }
    }

    /// - Parameter settings: 破棄の確認を出すか（`confirmsDiscardingChanges`。SET-05、K7。T52）を、破棄を始めるときに読む
    init(
        session: WorkspaceSession,
        commands: FileCommandEnvironment,
        settings: AppSettings,
        prompter: any ChangesPrompting = ChangesAlert()
    ) {
        self.session = session
        self.commands = commands
        self.settings = settings
        self.prompter = prompter
        locator = WorkspaceFileLocator(session: session)
        commitController = CommitViewController(composer: CommitComposer(repository: session.repository, remote: session.remote))
        super.init(nibName: nil, bundle: nil)
        commitController.canStartOperation = { [weak self] in self?.operationTask == nil && session.isTrusted }
        addChild(commitController)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observation?.cancel()
        operationTask?.cancel()
    }

    // MARK: - ビュー

    override func loadView() {
        let outline = outlineView
        // 標準のサイドバーの見た目（ファイルのナビゲータと同じ）
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.headerView = nil
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("change"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.allowsTypeSelect = true
        outline.autosaveExpandedItems = false
        outline.dataSource = self
        outline.delegate = self
        outline.menu = makeContextMenu()
        outline.target = self
        outline.action = #selector(outlineViewClicked(_:))
        outline.doubleAction = #selector(outlineViewDoubleClicked(_:))
        outline.setAccessibilityLabel(ChangesPresentation.navigatorTitle)
        outline.setAccessibilityIdentifier(Self.outlineAccessibilityIdentifier)

        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        footerLabel.font = .preferredFont(forTextStyle: .footnote)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.isHidden = true

        placeholderView.setAccessibilityIdentifier(Self.placeholderAccessibilityIdentifier)
        placeholderView.button.target = self
        placeholderView.button.action = #selector(placeholderButtonPressed(_:))

        let commitView = commitController.view
        commitView.isHidden = true
        let view = NSView()
        for subview in [scrollView, footerLabel, commitView, placeholderView] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        footerAboveCommit = footerLabel.bottomAnchor.constraint(equalTo: commitView.topAnchor, constant: -6)
        footerAtBottom = footerLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerLabel.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 4),
            footerLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            footerLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            footerAtBottom,
            commitView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            commitView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            commitView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            placeholderView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            placeholderView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            placeholderView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
        ])
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        apply(Self.content(of: session.repository))
        observeRepository()
    }

    /// ナビゲータを選んだときにフォーカスを置くビュー
    var preferredFirstResponder: NSView {
        if case .list = content { outlineView } else { placeholderView.button.isHidden ? outlineView : placeholderView.button }
    }

    /// リポジトリの状態を購読する。購読はこのビューコントローラの寿命に結び付ける
    private func observeRepository() {
        let repository = session.repository
        observation = Task { [weak self] in
            for await content in Observations({ Self.content(of: repository) }) {
                guard let self else { return }
                self.apply(content)
                // マージが進行中になったら、マージのメッセージを入力欄に入れる（K12）
                await self.commitController.composer.repositoryDidChange()
            }
        }
    }

    /// 中身を入れ替える。一覧は作り直し、選んでいた行（グループとパスが同じもの）を選び直す
    func apply(_ content: Content) {
        guard content != self.content || groupNodes.isEmpty else { return }
        self.content = content
        switch content {
        case .placeholder(let placeholder):
            groupNodes = []
            outlineView.reloadData()
            scrollView.isHidden = true
            footerLabel.isHidden = true
            setCommitAreaVisible(false)
            placeholderView.isHidden = false
            placeholderView.configure(placeholder)
        case .list(let list, let refreshFailed):
            let selected = Set(selectedItems.map(\.id))
            groupNodes = list.groups.map(GroupNode.init)
            outlineView.reloadData()
            groupNodes.forEach { outlineView.expandItem($0) }
            let rows = IndexSet(groupNodes.flatMap(\.children).filter { selected.contains($0.item.id) }.map { outlineView.row(forItem: $0) }.filter { $0 >= 0 })
            outlineView.selectRowIndexes(rows, byExtendingSelection: false)
            scrollView.isHidden = false
            setCommitAreaVisible(true)
            footerLabel.isHidden = !refreshFailed
            footerLabel.stringValue = refreshFailed ? ChangesPresentation.refreshFailed : ""
            if list.isEmpty {
                placeholderView.isHidden = false
                placeholderView.configure(ChangesPresentation.Placeholder(title: ChangesPresentation.noChanges))
            } else {
                placeholderView.isHidden = true
            }
        }
    }

    /// コミットの入力欄を出す・隠す。隠すときは、読み直しの失敗の 1 行を下端に付ける（T47）
    private func setCommitAreaVisible(_ visible: Bool) {
        let commitView = commitController.view
        guard commitView.isHidden == visible else { return }
        commitView.isHidden = !visible
        footerAtBottom.isActive = !visible
        footerAboveCommit.isActive = visible
        commitController.updateControls()
    }

    @objc private func placeholderButtonPressed(_ sender: NSButton) {
        guard case .placeholder(let placeholder) = content else { return }
        switch placeholder.button {
        case .trust?:
            NSApp.sendAction(#selector(WorkspaceWindowController.trustWorkspace(_:)), to: nil, from: sender)
        case .createRepository?:
            createRepository()
        case nil:
            break
        }
    }

    /// リポジトリを作る（WS-06、GIT-10）。信頼済みでリポジトリでないときだけ
    func createRepository() {
        guard operationTask == nil else { return }
        perform { repository in try await repository.initializeRepository() }
    }

    // MARK: - 選択

    /// 選んでいる行（表示の順）
    var selectedItems: [ChangeItem] {
        outlineView.selectedRowIndexes.compactMap { (outlineView.item(atRow: $0) as? ItemNode)?.item }
    }

    /// 項目の行を選び、見える位置へスクロールする（次・前のファイル。T45）。一覧になければ何もしない。差分は開かない
    func selectItem(_ id: ChangeItem.ID) {
        guard let node = groupNodes.flatMap(\.children).first(where: { $0.item.id == id }) else { return }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)
    }

    /// 操作の対象の行。コンテキストメニューから選択の外の行で呼ばれたら、その行だけ（Finder と同じ）
    func targetItems(for sender: Any?) -> [ChangeItem] {
        let clicked = outlineView.clickedRow
        if (sender as? NSMenuItem)?.menu === outlineView.menu, clicked >= 0,
           !outlineView.selectedRowIndexes.contains(clicked) {
            return [(outlineView.item(atRow: clicked) as? ItemNode)?.item].compactMap(\.self)
        }
        return selectedItems
    }

    /// 操作を始められるか（信頼済みで読み込み済み、ほかの操作とコミットが動いていない）
    var canOperate: Bool {
        guard session.isTrusted, operationTask == nil, commitController.commitTask == nil, case .list = content else { return false }
        return true
    }

    // MARK: - 差分を開く（T43。計画 2 の K4、K5。仕様 DF-13）

    @objc private func outlineViewClicked(_ sender: Any?) {
        openDiff(atRow: outlineView.clickedRow, presentation: .preview)
    }

    @objc private func outlineViewDoubleClicked(_ sender: Any?) {
        openDiff(atRow: outlineView.clickedRow, presentation: .pinned)
    }

    /// 行の差分を開く。シングルクリックはプレビュー、ダブルクリックは固定（ファイルツリーと同じ）。
    /// 比較対象はグループの既定（K5）。ワークスペースの外のファイルはリポジトリのパスで開く（T55）。
    /// 複数選択（⌘、⇧ クリック）のシングルクリックと、UTF-8 でないパスでは開かない
    func openDiff(atRow row: Int, presentation: FileOpenRequest.Presentation) {
        guard row >= 0, presentation == .pinned || outlineView.selectedRowIndexes == IndexSet(integer: row),
              let item = (outlineView.item(atRow: row) as? ItemNode)?.item, let location = item.diffLocation
        else { return }
        session.documents.openDiff(location, comparison: .default(for: item.group), presentation: presentation)
    }

    // MARK: - 操作（GIT-02、GIT-03）

    @objc func stageSelectedChanges(_ sender: Any?) {
        let targets = ChangeAction.stage.targets(in: targetItems(for: sender))
        guard canOperate, !targets.isEmpty else { return }
        perform { repository in try await repository.stage(ChangeAction.paths(of: targets)) }
    }

    @objc func unstageSelectedChanges(_ sender: Any?) {
        let targets = ChangeAction.unstage.targets(in: targetItems(for: sender))
        guard canOperate, !targets.isEmpty else { return }
        perform { repository in try await repository.unstage(ChangeAction.paths(of: targets)) }
    }

    /// 変更を破棄…（確認つき。K7、K8。確認は設定で切れる。T52）
    @objc func discardSelectedChanges(_ sender: Any?) {
        let targets = ChangeAction.discard.targets(in: targetItems(for: sender))
        guard canOperate, !targets.isEmpty, let window = view.window else { return }
        let confirmation = settings.confirmsDiscardingChanges
            ? ChangesPresentation.discardConfirmation(for: targets, unsavedDocumentNames: unsavedDocumentNames(among: targets))
            : nil
        let prompter = prompter
        operationTask = Task { [weak self] in
            if let confirmation, await !prompter.confirmDiscard(confirmation, on: window) {
                self?.operationTask = nil
                return
            }
            guard let self else { return }
            do {
                let snapshot = try await session.repository.discard(ChangeAction.discardItems(of: targets))
                if let notice = ChangesPresentation.snapshotExclusionNotice(for: snapshot) {
                    await prompter.inform(notice, on: window)
                }
            } catch {
                report(error)
            }
            operationTask = nil
        }
    }

    /// 対象のうち、未保存の変更がある開いている文書の名前（K8）
    func unsavedDocumentNames(among items: [ChangeItem]) -> [String] {
        items.compactMap { item in
            guard let path = item.workspacePath, let document = session.documents.document(at: path), document.hasUnsavedChanges else { return nil }
            return document.name
        }
    }

    /// ファイル > Finder に表示（⌥⌘R）とコンテキストメニュー。削除したファイルとワークスペースの外のファイルは除く
    @objc func showInFinder(_ sender: Any?) {
        let urls = Self.revealablePaths(of: targetItems(for: sender)).map { locator.fileURL(for: $0) }
        guard !urls.isEmpty else { return }
        commands.revealInFinder(urls)
    }

    /// Finder に表示できるワークスペースのパス
    static func revealablePaths(of items: [ChangeItem]) -> [WorkspacePath] {
        var seen = Set<WorkspacePath>()
        return items.compactMap { item in
            guard item.kind != .deleted, let path = item.workspacePath, seen.insert(path).inserted else { return nil }
            return path
        }
    }

    /// リポジトリの書き込みを始め、失敗したらシートで知らせる。状態はモデルが読み直す
    private func perform(_ operation: @escaping @MainActor (RepositoryModel) async throws -> Void) {
        let repository = session.repository
        operationTask = Task { [weak self] in
            do {
                try await operation(repository)
            } catch {
                self?.report(error)
            }
            self?.operationTask = nil
        }
    }

    private func report(_ error: any Error) {
        logger.error("A Git operation failed: \(String(describing: error), privacy: .private)")
        ErrorPresenter().present(error, for: view.window)
    }

    // MARK: - メニュー

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: SourceControlStrings.stage, action: #selector(stageSelectedChanges(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SourceControlStrings.unstage, action: #selector(unstageSelectedChanges(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SourceControlStrings.discard, action: #selector(discardSelectedChanges(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: FileCommandTitles.showInFinder, action: #selector(showInFinder(_:)), keyEquivalent: "")
        return menu
    }
}

extension ChangesNavigatorViewController: NSMenuItemValidation {
    /// ステージ、アンステージ、破棄は、操作を始められて、選んだ行（コンテキストメニューではクリックした行）に対象があるときだけ。
    /// Finder に表示は、表示できるファイルがあるときだけ
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let items = targetItems(for: menuItem)
        return switch menuItem.action {
        case #selector(stageSelectedChanges(_:)):
            canOperate && ChangeAction.stage.isAvailable(for: items)
        case #selector(unstageSelectedChanges(_:)):
            canOperate && ChangeAction.unstage.isAvailable(for: items)
        case #selector(discardSelectedChanges(_:)):
            canOperate && ChangeAction.discard.isAvailable(for: items)
        case #selector(showInFinder(_:)):
            !Self.revealablePaths(of: items).isEmpty
        default:
            true
        }
    }
}

// MARK: - 一覧

/// グループの行
final class GroupNode {
    let group: ChangeGroup
    let children: [ItemNode]

    init(_ group: ChangeList.Group) {
        self.group = group.group
        children = group.items.map(ItemNode.init)
    }
}

/// ファイルの行
final class ItemNode {
    let item: ChangeItem

    init(_ item: ChangeItem) {
        self.item = item
    }
}

extension ChangesNavigatorViewController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        switch item {
        case nil: groupNodes.count
        case let group as GroupNode: group.children.count
        default: 0
        }
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let group = item as? GroupNode {
            return group.children[index]
        }
        return groupNodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is GroupNode
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        item is GroupNode
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is ItemNode
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        switch item {
        case let group as GroupNode:
            let cell = outlineView.makeView(withIdentifier: ChangeGroupCellView.reuseIdentifier, owner: self) as? ChangeGroupCellView
                ?? ChangeGroupCellView(frame: .zero)
            cell.configure(title: ChangesPresentation.title(of: group.group), count: group.children.count)
            return cell
        case let node as ItemNode:
            let cell = outlineView.makeView(withIdentifier: ChangeCellView.reuseIdentifier, owner: self) as? ChangeCellView
                ?? ChangeCellView(frame: .zero)
            cell.configure(node.item, icon: iconProvider.icon(forFileNamed: ChangesPresentation.fileName(of: node.item.path)))
            return cell
        default:
            return nil
        }
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? ItemNode).map { ChangesPresentation.fileName(of: $0.item.path) }
    }
}
