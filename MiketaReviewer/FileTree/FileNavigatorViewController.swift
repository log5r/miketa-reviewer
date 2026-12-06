import AppKit
import QuickLookUI
import WorkspaceKit

/// ファイルのナビゲータの中身。ファイルツリーを view-based の `NSOutlineView` で表示する（仕様 FT-01、FT-05、FT-06、設計書 2.5）。
///
/// - データソースは、最後に反映したモデルの写し（`appliedSnapshot`）から答える。モデルの `revision` を `Observations` で
///   購読し、前の写しとの差を行の挿入・削除・再読込・展開・折りたたみにする。`reloadData()` は最初の表示でだけ使う
/// - 展開と折りたたみはモデルを通す。ユーザーの操作ではアウトラインに展開させずにモデルを変え、差の反映で行を展開する
/// - ファイルを開く要求は `WorkspaceSession.requestOpen(_:)` に出す（シングルクリックはプレビュー、ダブルクリックと ⌘↓ は
///   固定、キーボードで選択を移したときは選択が止まってからプレビュー）。受け手は開いている文書の一覧（T11）
/// - コマンド（Finder に表示、Quick Look、パスのコピー）は、メインメニューとコンテキストメニューから同じセレクタで届く
/// - ファイル操作（作成、名前変更、複製、ゴミ箱。T14）は `FileNavigatorViewController+FileOperations.swift`、
///   移動とコピー＆ペースト（ドラッグ＆ドロップ、⌘C・⌘V。T15）は `FileNavigatorViewController+Transfer.swift`
final class FileNavigatorViewController: NSViewController {
    /// UI テストでツリーを探すための識別子（NFR-09）。行の名前の要素の識別子は項目の相対パス
    static let outlineAccessibilityIdentifier = "file-tree"

    let session: WorkspaceSession
    /// 手元の絶対パスと URL の作り方
    let locator: WorkspaceFileLocator
    /// ペーストボードと Finder に表示
    let commands: FileCommandEnvironment

    /// ツリーのアウトライン
    let outlineView = FileTreeOutlineView()
    /// データソースが答える写し（最後に反映したもの）
    private(set) var appliedSnapshot: FileTreeSnapshot
    /// モデルの差を反映している最中か。この間の展開・折りたたみはモデルに伝えず、選択の変化では開く要求を出さない
    private var isApplyingModelChanges = false
    private var observationTask: Task<Void, Never>?
    /// リポジトリの状態の購読（T41）
    private var gitObservationTask: Task<Void, Never>?
    /// 行に出す Git の状態（T41。設計 2.5）。読み込み済みでなければ空
    private(set) var gitStatusMap = FileGitStatusMap.empty
    private let iconProvider = FileTreeIconProvider()

    /// キーボードで選択を移したときに、プレビューの要求を出す時期（テストでは間隔を短くする）
    var settling = KeyboardSelectionSettling()
    /// 要求を出す時刻まで眠るタスク。待っていなければ nil（テストは終わるのを待つ）
    private(set) var settlingTask: Task<Void, Never>?
    /// 選択を移したキーが離されたことを知るための、アプリ内のイベントモニタ。待っている間だけ置く
    private var keyMonitor: Any?

    /// 制御している Quick Look のパネル
    private var controlledPreviewPanel: QLPreviewPanel?

    // MARK: ファイル操作の状態（T14）

    /// 名前を編集している行
    struct NameEditing {
        let node: FileTreeNode
        let cell: FileTreeCellView
    }

    /// 名前を編集している行。なければ nil
    var nameEditing: NameEditing?
    /// 名前の編集の間に、編集している行の作り直し（`reload`）を後に回したか
    var reloadsAfterNameEditing = false
    /// 操作の結果の行が監視から届いたら選ぶ項目（設計書 2.5）
    struct PendingReveal {
        var paths: [WorkspacePath]
        /// 届いたら名前の編集を始めるか（新規作成）
        var editsName: Bool
    }

    var pendingReveal: PendingReveal?
    /// 利用者が選択を変えた回数。操作の間に選択が変わったら、結果の行を選ばない
    var userSelectionGeneration = 0
    /// 結果の行を選んでいる最中か（この選択の変化は利用者のものとして数えない）
    var isRevealingPendingRows = false
    /// 実行中のファイル操作。終わると nil に戻る（テストは終わりを待つ）
    var fileOperationTask: Task<Void, Never>?

    init(session: WorkspaceSession, commands: FileCommandEnvironment) {
        self.session = session
        self.commands = commands
        locator = WorkspaceFileLocator(session: session)
        appliedSnapshot = session.fileTree.snapshot()
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observationTask?.cancel()
        gitObservationTask?.cancel()
        settlingTask?.cancel()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    // MARK: - ビュー

    override func loadView() {
        let outline = outlineView
        // 標準のサイドバーの見た目。行の高さとアイコンの大きさは、システム設定のサイドバーのアイコンの大きさに従う
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.headerView = nil
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.allowsTypeSelect = true
        // 展開状態はウィンドウの状態として自分で保存する（WS-05）
        outline.autosaveExpandedItems = false
        outline.dataSource = self
        outline.delegate = self
        outline.keyHandler = self
        outline.target = self
        outline.action = #selector(outlineViewClicked(_:))
        outline.doubleAction = #selector(outlineViewDoubleClicked(_:))
        outline.menu = makeContextMenu()
        outline.backgroundMenu = makeBackgroundMenu()
        outline.setAccessibilityLabel(String(localized: "Files", comment: "Name of the navigator that shows the file tree"))
        outline.setAccessibilityIdentifier(Self.outlineAccessibilityIdentifier)
        configureDragAndDrop()

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        // サイドバーの背景（すりガラス）を見せる
        scrollView.drawsBackground = false
        view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        outlineView.reloadData()
        expandItems(in: appliedSnapshot)
        observeFileTree()
        observeRepository()
    }

    /// 写しで展開している項目を、浅いものから展開する（最初の表示）
    private func expandItems(in snapshot: FileTreeSnapshot) {
        isApplyingModelChanges = true
        defer { isApplyingModelChanges = false }
        var pending = snapshot.children(of: session.fileTree.root)
        while !pending.isEmpty {
            let node = pending.removeFirst()
            guard snapshot.isExpanded(node) else { continue }
            outlineView.expandItem(node)
            pending += snapshot.children(of: node)
        }
    }

    // MARK: - モデルの差の反映（設計書 2.4、2.5）

    /// モデルの変化を購読する。購読はこのビューコントローラの寿命に結び付ける
    private func observeFileTree() {
        let tree = session.fileTree
        observationTask = Task { [weak self] in
            for await _ in Observations({ tree.revision }) {
                guard let self else { return }
                self.applyModelChanges()
            }
        }
    }

    /// リポジトリの状態を購読し、行の Git の状態を直す（T41。設計 2.5。仕様 FT-03）
    private func observeRepository() {
        let repository = session.repository
        let observations = Observations { FileGitStatusMap(state: repository.state) }
        gitObservationTask = Task { [weak self] in
            for await map in observations {
                guard let self else { return }
                self.applyGitStatus(map)
            }
        }
    }

    /// 表を入れ替え、見えている行のセルだけを直す（行を作り直さないので、選択と名前の編集はそのまま）。
    /// 見えていない行は、表示するときに `outlineView(_:viewFor:item:)` で付ける
    func applyGitStatus(_ map: FileGitStatusMap) {
        guard map != gitStatusMap else { return }
        gitStatusMap = map
        guard isViewLoaded else { return }
        let rows = outlineView.rows(in: outlineView.visibleRect)
        guard rows.length > 0 else { return }
        for row in rows.location..<(rows.location + rows.length) {
            guard let node = outlineView.item(atRow: row) as? FileTreeNode,
                  let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileTreeCellView
            else { continue }
            cell.updateGitDecoration(gitDecoration(for: node))
        }
    }

    /// 行の Git の状態
    func gitDecoration(for node: FileTreeNode) -> FileTreeGitDecoration {
        FileTreeGitDecoration(map: gitStatusMap, path: node.path, isDirectory: node.isExpandable)
    }

    /// 最後に反映した写しから今のモデルまでの差を、行の操作にして当てる
    func applyModelChanges() {
        let snapshot = session.fileTree.snapshot()
        guard snapshot.revision != appliedSnapshot.revision else { return }
        let difference = snapshot.difference(from: appliedSnapshot)
        var operations = FileTreeRowUpdate.operations(for: difference, in: snapshot, root: session.fileTree.root)
        // データソースは、行の操作の前に後の写しから答えるようにする
        appliedSnapshot = snapshot
        guard isViewLoaded, !operations.isEmpty else { return }
        // 名前を編集している行は作り直さず、編集の後に回す（設計書 2.5）
        if let editing = nameEditing {
            operations.removeAll { operation in
                guard case .reload(let node) = operation, node === editing.node else { return false }
                reloadsAfterNameEditing = true
                return true
            }
        }

        let anchor = ScrollAnchor(capturing: outlineView)
        let selected = selectedNodes
        // 折りたたむ階層の中に選択があれば、折りたたむ項目を選ぶ（Finder と同じ）
        let collapsedWithSelection = operations.compactMap { operation -> FileTreeNode? in
            guard case .collapse(let node) = operation,
                  selected.contains(where: { $0.path.isDescendant(of: node.path) })
            else { return nil }
            return node
        }

        isApplyingModelChanges = true
        defer { isApplyingModelChanges = false }
        outlineView.apply(operations)
        let rows = IndexSet(collapsedWithSelection.map(outlineView.row(forItem:)).filter { $0 >= 0 })
        if !rows.isEmpty {
            outlineView.selectRowIndexes(rows, byExtendingSelection: true)
        }
        anchor?.restore(in: outlineView)
        // 名前を編集している行が消えたら編集をやめ、操作の結果の行が届いていれば選ぶ（T14）
        if let editing = nameEditing, outlineView.row(forItem: editing.node) < 0 || !editing.cell.isEditingName {
            finishEditingName(commit: false)
        }
        revealPendingRows()
    }

    // MARK: - 選択

    /// 選択している項目（表示順）
    var selectedNodes: [FileTreeNode] {
        outlineView.selectedRowIndexes.compactMap(node(atRow:))
    }

    private func node(atRow row: Int) -> FileTreeNode? {
        outlineView.item(atRow: row) as? FileTreeNode
    }

    /// コマンドの対象（表示順）。コンテキストメニューからは、クリックした行が選択に含まれていれば選択全体、
    /// 含まれていなければクリックした行だけ（Finder と同じ）。それ以外からは選択
    func targetNodes(for sender: Any?) -> [FileTreeNode] {
        // 行のない場所のコンテキストメニューには対象がない（ルートに作る）
        if let item = sender as? NSMenuItem, let menu = item.menu, menu === outlineView.backgroundMenu {
            return []
        }
        let rows: IndexSet
        if let item = sender as? NSMenuItem, item.menu === outlineView.menu, outlineView.clickedRow >= 0 {
            let clicked = outlineView.clickedRow
            rows = outlineView.selectedRowIndexes.contains(clicked) ? outlineView.selectedRowIndexes : IndexSet(integer: clicked)
        } else {
            rows = outlineView.selectedRowIndexes
        }
        return rows.compactMap(node(atRow:))
    }

    /// 開く要求を出せる項目か。通常のファイルとファイルへのリンクだけ（設計書 2.5）。
    /// ディレクトリ、FIFO など（読むと止まりうる）、壊れたリンクでは出さない
    static func opensAsFile(_ node: FileTreeNode) -> Bool {
        switch node.entry.kind {
        case .file: true
        case .symbolicLink(let target): target.kind == .file
        case .directory, .other: false
        }
    }

    // MARK: - クリック（仕様 FT-01、ED-10）

    @objc private func outlineViewClicked(_ sender: Any?) {
        handleClick(onRow: outlineView.clickedRow)
    }

    @objc private func outlineViewDoubleClicked(_ sender: Any?) {
        handleDoubleClick(onRow: outlineView.clickedRow)
    }

    /// シングルクリック: ファイルを 1 つだけ選んだらプレビューで開く。複数選択（⌘、⇧ クリック）では開かない
    func handleClick(onRow row: Int) {
        guard row >= 0, outlineView.selectedRowIndexes == IndexSet(integer: row),
              let node = node(atRow: row), Self.opensAsFile(node)
        else { return }
        cancelKeyboardSettling()
        session.requestOpen(FileOpenRequest(path: node.path, presentation: .preview))
    }

    /// ダブルクリック: ファイルは固定のタブで開き、フォルダは展開・折りたたみ
    func handleDoubleClick(onRow row: Int) {
        guard row >= 0, let node = node(atRow: row) else { return }
        if node.isExpandable {
            if outlineView.isItemExpanded(node) {
                session.fileTree.collapse(node)
            } else {
                session.fileTree.expand(node)
            }
        } else if Self.opensAsFile(node) {
            cancelKeyboardSettling()
            session.requestOpen(FileOpenRequest(path: node.path, presentation: .pinned))
        }
    }

    // MARK: - キーボードで選択を移したとき（仕様 ED-10、計画 8 章 E1）

    /// キーボードで選択が変わった。キーを離して選択が止まってから、プレビューの要求を出す
    private func keyboardSelectionDidChange(keyCode: UInt16) {
        settling.selectionChanged(byKey: keyCode, at: .now)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleMonitoredKeyEvent(event)
                }
                return event
            }
        }
        scheduleSettling()
    }

    /// 待っている間のキーの押下と離し（イベントモニタから。テストからも呼ぶ）
    func handleMonitoredKeyEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown: settling.keyPressed(event.keyCode, at: .now)
        case .keyUp: settling.keyReleased(event.keyCode, at: .now)
        default: return
        }
        scheduleSettling()
    }

    private func scheduleSettling() {
        settlingTask?.cancel()
        guard let deadline = settling.deadline else {
            settlingTask = nil
            removeKeyMonitor()
            return
        }
        settlingTask = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch {
                return
            }
            self?.settlingDeadlineReached()
        }
    }

    private func settlingDeadlineReached() {
        guard settling.fireIfDue(at: .now) else {
            scheduleSettling()
            return
        }
        settlingTask = nil
        removeKeyMonitor()
        let rows = outlineView.selectedRowIndexes
        guard rows.count == 1, let row = rows.first, let node = node(atRow: row), Self.opensAsFile(node) else { return }
        session.requestOpen(FileOpenRequest(path: node.path, presentation: .preview))
    }

    func cancelKeyboardSettling() {
        settling.cancel()
        settlingTask?.cancel()
        settlingTask = nil
        removeKeyMonitor()
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    // MARK: - コマンド（仕様 FT-05、設計書 2.1、2.5）

    /// ファイル > タブで開く、コンテキストメニュー、ツリーの ⌘↓（アウトラインのキー入力）。ファイルだけを表示順に、固定のタブで開く
    @objc func openInTab(_ sender: Any?) {
        let files = targetNodes(for: sender).filter(Self.opensAsFile)
        guard !files.isEmpty else { return }
        cancelKeyboardSettling()
        for file in files {
            session.requestOpen(FileOpenRequest(path: file.path, presentation: .pinned))
        }
    }

    /// ファイル > Finder に表示（⌥⌘R）。複数のときは、すべてを選択した状態で表示する
    @objc func showInFinder(_ sender: Any?) {
        let urls = targetNodes(for: sender).map { locator.fileURL(for: $0.path) }
        guard !urls.isEmpty else { return }
        commands.revealInFinder(urls)
    }

    /// 編集 > パスをコピー（⌥⌘C）。複数のときは表示順に改行で区切る
    @objc func copyPath(_ sender: Any?) {
        let paths = targetNodes(for: sender).map(\.path)
        guard !paths.isEmpty else { return }
        write(FileTreePathText.absolutePaths(paths, locator: locator))
    }

    /// 編集 > 相対パスをコピー（⌥⇧⌘C）。複数のときは表示順に改行で区切る
    @objc func copyRelativePath(_ sender: Any?) {
        let paths = targetNodes(for: sender).map(\.path)
        guard !paths.isEmpty else { return }
        write(FileTreePathText.relativePaths(paths))
    }

    /// 選んだ項目を、エージェントの入力欄に参照として入れる（FT-07。T66）
    @objc func addToAgentContext(_ sender: Any?) {
        let paths = targetNodes(for: sender).map(\.path)
        guard !paths.isEmpty, let receiver = agentReferenceReceiver, receiver.canAddReferencesToAgent else { return }
        receiver.addReferencesToAgent(paths: paths)
    }

    /// エージェントの参照を受け取るウィンドウ（ウィンドウコントローラ）
    private var agentReferenceReceiver: (any AgentReferenceReceiving)? {
        view.window?.windowController as? any AgentReferenceReceiving
    }

    private func write(_ string: String) {
        commands.pasteboard.clearContents()
        commands.pasteboard.setString(string, forType: .string)
    }

    /// ファイル > クイックルック（⌘Y、ツリーでは Space）。パネルが開いていれば閉じる
    @objc func toggleQuickLook(_ sender: Any?) {
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        let targets = targetNodes(for: sender)
        guard !targets.isEmpty else { return }
        // コンテキストメニューで選択の外の行を対象にしたら、その行を選ぶ（パネルは選択を表示する）
        if !targets.elementsEqual(selectedNodes, by: ===) {
            outlineView.selectRowIndexes(IndexSet(targets.map(outlineView.row(forItem:)).filter { $0 >= 0 }), byExtendingSelection: false)
        }
        // パネルはキーウィンドウの応答者の連鎖から制御する相手を探す
        view.window?.makeFirstResponder(outlineView)
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    // MARK: - コンテキストメニュー（仕様 FT-05）

    /// メインメニューと同じセレクタを、このビューコントローラに送る
    private func makeContextMenu() -> NSMenu {
        makeMenu([
            (FileCommandTitles.openInTab, #selector(openInTab(_:))),
            nil,
            (FileCommandTitles.showInFinder, #selector(showInFinder(_:))),
            (FileCommandTitles.quickLook, #selector(toggleQuickLook(_:))),
            nil,
            (FileCommandTitles.newFile, #selector(createFile(_:))),
            (FileCommandTitles.newFolder, #selector(createFolder(_:))),
            nil,
            (FileCommandTitles.rename, #selector(renameFileItem(_:))),
            (FileCommandTitles.duplicate, #selector(duplicateFileItems(_:))),
            (FileCommandTitles.moveToTrash, #selector(moveFileItemsToTrash(_:))),
            nil,
            // 編集メニューの「コピー」「ペースト」と同じセレクタ（T15）。Finder と同じくコンテキストメニューにも置く（G57）
            (FileCommandTitles.copy, #selector(copyFileItems(_:))),
            (FileCommandTitles.paste, #selector(pasteFileItems(_:))),
            nil,
            (FileCommandTitles.copyPath, #selector(copyPath(_:))),
            (FileCommandTitles.copyRelativePath, #selector(copyRelativePath(_:))),
            nil,
            (AgentStrings.addToAgentContext, #selector(addToAgentContext(_:))),
        ])
    }

    /// 行のない場所のコンテキストメニュー。ルートに作る（T14）、ルートに貼り付ける（T24）
    private func makeBackgroundMenu() -> NSMenu {
        makeMenu([
            (FileCommandTitles.newFile, #selector(createFile(_:))),
            (FileCommandTitles.newFolder, #selector(createFolder(_:))),
            nil,
            (FileCommandTitles.paste, #selector(pasteFileItems(_:))),
        ])
    }

    /// 項目（nil は区切り）のメニュー。項目はこのビューコントローラに送る
    private func makeMenu(_ items: [(String, Selector)?]) -> NSMenu {
        let menu = NSMenu()
        for entry in items {
            guard let (title, action) = entry else {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }
}

// MARK: - メニューの有効・無効

extension FileNavigatorViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(showInFinder(_:)), #selector(copyPath(_:)), #selector(copyRelativePath(_:)), #selector(toggleQuickLook(_:)):
            !targetNodes(for: menuItem).isEmpty
        case #selector(openInTab(_:)):
            targetNodes(for: menuItem).contains(where: Self.opensAsFile)
        case #selector(createFile(_:)), #selector(createFolder(_:)):
            canStartFileOperation
        case #selector(renameFileItem(_:)):
            canStartFileOperation && targetNodes(for: menuItem).count == 1
        case #selector(duplicateFileItems(_:)), #selector(moveFileItemsToTrash(_:)):
            canStartFileOperation && !targetNodes(for: menuItem).isEmpty
        case #selector(copyFileItems(_:)):
            !targetNodes(for: menuItem).isEmpty
        case #selector(addToAgentContext(_:)):
            (agentReferenceReceiver?.canAddReferencesToAgent ?? false) && !targetNodes(for: menuItem).isEmpty
        case #selector(pasteFileItems(_:)):
            canStartFileOperation && pasteTransfer(for: menuItem) != nil
        default:
            true
        }
    }
}

// MARK: - データソースと delegate

extension FileNavigatorViewController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    /// `item` が nil なら最上位（ルートの子）
    private func children(of item: Any?) -> [FileTreeNode] {
        appliedSnapshot.children(of: (item as? FileTreeNode) ?? session.fileTree.root)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        children(of: item).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        children(of: item)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileTreeNode)?.isExpandable ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileTreeNode else { return nil }
        let cell = outlineView.makeView(withIdentifier: FileTreeCellView.reuseIdentifier, owner: self) as? FileTreeCellView
            ?? FileTreeCellView(frame: .zero)
        // 名前を編集しているセルが別の行に使い回されるなら、編集をやめる（T14）
        if let editing = nameEditing, editing.cell === cell, editing.node !== node {
            finishEditingName(commit: false)
        }
        // アイコンは見えている行についてだけ、種類ごとのキャッシュから取る
        cell.configure(name: node.name, icon: iconProvider.icon(for: node.entry), identifier: node.path.description, git: gitDecoration(for: node))
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? FileTreeNode)?.name
    }

    /// ユーザーの展開はモデルに伝え、行の展開は差の反映に任せる（設計書 2.5）
    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard !isApplyingModelChanges else { return true }
        if let node = item as? FileTreeNode {
            session.fileTree.expand(node)
        }
        return false
    }

    /// ユーザーの折りたたみはモデルに伝え、行の折りたたみは差の反映に任せる（設計書 2.5）
    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
        guard !isApplyingModelChanges else { return true }
        if let node = item as? FileTreeNode {
            session.fileTree.collapse(node)
        }
        return false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if let panel = controlledPreviewPanel, panel.isVisible {
            panel.reloadData()
        }
        // 利用者が選択を変えたら、操作の結果の行は選ばない（T14）
        if !isApplyingModelChanges, !isRevealingPendingRows {
            userSelectionGeneration += 1
            pendingReveal = nil
        }
        // プログラムによる変化（差の反映）とクリックでは、ここで開く要求を出さない
        guard !isApplyingModelChanges, let event = outlineView.keyEventInProgress else { return }
        keyboardSelectionDidChange(keyCode: event.keyCode)
    }
}

// MARK: - キー入力

extension FileNavigatorViewController: FileTreeOutlineViewKeyHandling {
    func fileTreeOutlineView(_ outlineView: FileTreeOutlineView, perform command: FileTreeKeyCommand) {
        switch command {
        case .toggleQuickLook: toggleQuickLook(nil)
        case .openInTab: openInTab(nil)
        case .rename: renameFileItem(nil)
        case .moveToTrash: moveFileItemsToTrash(nil)
        }
    }
}

// MARK: - Quick Look（仕様 FT-06）

extension FileNavigatorViewController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    // パネルの制御のメソッドは NSObject のカテゴリで、隔離が付いていない。パネルはメインスレッドから呼ぶ
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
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

    /// パネルに出すファイル（選択の表示順）
    private var previewURLs: [URL] {
        selectedNodes.map { locator.fileURL(for: $0.path) }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURLs.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let urls = previewURLs
        return urls.indices.contains(index) ? urls[index] as NSURL : nil
    }

    /// パネルが開いている間の矢印キーはアウトラインに渡し、選択を移す（選択が変わるとパネルを読み直す）
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        outlineView.keyDown(with: event)
        return true
    }

    /// パネルが開くときと閉じるときに、行のアイコンから広がるようにする
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let url = (item as? NSURL) as URL?,
              let node = selectedNodes.first(where: { locator.fileURL(for: $0.path) == url })
        else { return .zero }
        let row = outlineView.row(forItem: node)
        guard row >= 0, let window = outlineView.window else { return .zero }
        let rect = outlineView.frameOfCell(atColumn: 0, row: row)
        guard outlineView.visibleRect.intersects(rect) else { return .zero }
        let iconRect = NSRect(x: rect.minX, y: rect.minY, width: rect.height, height: rect.height)
        return window.convertToScreen(outlineView.convert(iconRect, to: nil))
    }
}

// MARK: - スクロール位置を保つ

/// 差を反映する前に見えている項目とその表示位置を覚え、反映した後に最初に残っている項目を同じ位置に戻す（設計書 2.5）。
/// 先頭まで巻き戻しているときは覚えない（上に増えた行をそのまま見せる）
private struct ScrollAnchor {
    private let entries: [(node: FileTreeNode, offset: CGFloat)]

    /// 覚える行の数の上限（見えている行より十分に多い）
    private static let maximumEntries = 128

    init?(capturing outlineView: NSOutlineView) {
        guard let clipView = outlineView.enclosingScrollView?.contentView, outlineView.numberOfRows > 0 else { return nil }
        let bounds = clipView.bounds
        guard bounds.minY > -clipView.contentInsets.top + 0.5 else { return nil }
        let visibleRows = outlineView.rows(in: outlineView.convert(bounds, from: clipView))
        guard visibleRows.length > 0 else { return nil }
        var entries: [(FileTreeNode, CGFloat)] = []
        for row in visibleRows.location..<min(NSMaxRange(visibleRows), visibleRows.location + Self.maximumEntries) {
            guard let node = outlineView.item(atRow: row) as? FileTreeNode else { continue }
            let top = outlineView.convert(outlineView.rect(ofRow: row), to: clipView).minY
            entries.append((node, top - bounds.minY))
        }
        guard !entries.isEmpty else { return nil }
        self.entries = entries
    }

    func restore(in outlineView: NSOutlineView) {
        guard let scrollView = outlineView.enclosingScrollView else { return }
        let clipView = scrollView.contentView
        for (node, offset) in entries {
            let row = outlineView.row(forItem: node)
            guard row >= 0 else { continue }
            let top = outlineView.convert(outlineView.rect(ofRow: row), to: clipView).minY
            let delta = top - clipView.bounds.minY - offset
            guard abs(delta) > 0.5 else { return }
            var bounds = clipView.bounds
            bounds.origin.y += delta
            clipView.scroll(to: clipView.constrainBoundsRect(bounds).origin)
            scrollView.reflectScrolledClipView(clipView)
            return
        }
    }
}
