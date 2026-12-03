import AppKit
import WorkspaceKit

// ファイル操作（移動、コピー＆ペースト。T15。仕様 FT-02、FT-08、WS-01、設計書 2.5 の「移動とコピー＆ペースト」）。
//
// - ツリー内のドラッグ＆ドロップで移動し、Option を押していればコピーする（Finder と同じ）
// - 編集メニューの標準の「コピー」（⌘C）でファイル URL をペーストボードに書き、「ペースト」（⌘V）でワークスペースの中の
//   項目を貼り付け先にコピーする
// - 外からのドロップ（Finder、同じアプリの別のウィンドウのツリー）と、ワークスペースの外のファイルの貼り付けは受けない
//
// 操作は `WorkspaceSession` の入口に出し、ツリーへの反映は監視の経路に任せる（設計書 3.4）。動かした項目の行は、
// 監視から届いたときに選ぶ。

/// 受け付けたドロップ（または貼り付け）
struct FileTreeTransfer {
    let operation: FileTransferOperation
    /// 動かす項目（親と子が両方あれば親だけ。表示順）
    let items: [WorkspacePath]
    /// 移動先・コピー先のフォルダ（ルートならルートの項目）
    let directory: FileTreeNode
}

extension FileNavigatorViewController {
    /// ドラッグ＆ドロップの設定。ドロップはツリー内のドラッグの型だけを受ける。アプリの外へはコピーだけを許す
    func configureDragAndDrop() {
        outlineView.registerForDraggedTypes([FileTreePasteboard.treeItemType])
        outlineView.setDraggingSourceOperationMask([.move, .copy, .generic], forLocal: true)
        // Finder へのドラッグで元を移したり、ゴミ箱へのドラッグで削除したりさせない（暫定。設計書 11 章）
        outlineView.setDraggingSourceOperationMask(.copy, forLocal: false)
    }

    // MARK: - ドロップの判定

    /// ドラッグの操作のマスクから決める操作。移動（`.move`、⌘ の `.generic`）が含まれれば移動、コピーだけ（Option）ならコピー
    static func transferOperation(for mask: NSDragOperation) -> FileTransferOperation? {
        if mask.contains(.move) || mask.contains(.generic) { return .move }
        if mask.contains(.copy) { return .copy }
        return nil
    }

    /// 提案されたドロップ先（`NSOutlineView` の項目。nil は最上位）に当たるフォルダ。フォルダの上ならそのフォルダ、
    /// ファイルの上ならその親。行の間（`index` が 0 以上）は、その階層の親（提案された項目そのもの）
    func dropDirectory(forProposedItem item: Any?) -> FileTreeNode {
        let root = session.fileTree.root
        guard let node = item as? FileTreeNode else { return root }
        if node.isExpandable { return node }
        return node.parent ?? root
    }

    /// ドロップを受け付けるか。ツリー内（このアウトライン）からのドラッグで、ファイル操作を始められ、
    /// 自分の中や同じ場所だけへのドロップでないときだけ
    func proposedTransfer(for info: any NSDraggingInfo, proposedItem item: Any?) -> FileTreeTransfer? {
        guard canStartFileOperation,
              let source = info.draggingSource as? NSOutlineView, source === outlineView,
              let operation = Self.transferOperation(for: info.draggingSourceOperationMask)
        else { return nil }
        let directory = dropDirectory(forProposedItem: item)
        let paths = FileTreePasteboard.draggedPaths(in: info.draggingPasteboard)
        guard let items = FileTransferRules.items(paths, for: operation, into: directory.path) else { return nil }
        return FileTreeTransfer(operation: operation, items: items, directory: directory)
    }

    // MARK: - 移動とコピーの実行

    /// 項目を 1 つずつ動かす。失敗したらシートで知らせて残りをやめる。移動先のフォルダはモデルで展開し、
    /// 動かした項目の行が監視から届いたら選ぶ
    func perform(_ transfer: FileTreeTransfer) {
        guard canStartFileOperation else { return }
        // 閉じているフォルダは展開する（ルートでは何もしない）
        session.fileTree.expand(transfer.directory)
        let directory = transfer.directory.path
        let copyWord = FileOperationStrings.copyWord
        let generation = userSelectionGeneration
        runFileOperation { controller in
            var results: [WorkspacePath] = []
            for path in transfer.items {
                do {
                    switch transfer.operation {
                    case .move:
                        if let move = try await controller.session.moveItem(at: path, into: directory) {
                            results.append(move.destination)
                        }
                    case .copy:
                        results.append(try await controller.session.copyItem(at: path, into: directory, copyWord: copyWord))
                    }
                } catch {
                    controller.reveal(results, editingName: false, generation: generation)
                    await controller.reportFailure(transfer.operation == .move ? .move : .copy, name: path.name, error: error)
                    return
                }
            }
            controller.reveal(results, editingName: false, generation: generation)
        }
    }

    // MARK: - コピー＆ペースト（編集メニューの標準の項目）

    /// 編集 > コピー（⌘C）。対象のファイル URL をペーストボードに書く（親と子が両方あれば親だけ。表示順）
    @objc(copy:) func copyFileItems(_ sender: Any?) {
        let paths = WorkspacePath.outermost(targetNodes(for: sender).map(\.path))
        guard !paths.isEmpty else { return }
        FileTreePasteboard.writeFileURLs(paths.map(locator.fileURL(for:)), to: commands.pasteboard)
    }

    /// 編集 > ペースト（⌘V）。ペーストボードのワークスペースの中の項目を、貼り付け先にコピーする
    @objc(paste:) func pasteFileItems(_ sender: Any?) {
        guard canStartFileOperation, let transfer = pasteTransfer(for: sender) else { return }
        perform(transfer)
    }

    /// 貼り付け。貼り付け先は新規作成と同じ（選択中のフォルダか、選択中のファイルの親。選択がなければルート）。
    /// ペーストボードにワークスペースの外のものがある、自分の中へのコピーになる、などで受け付けなければ nil
    func pasteTransfer(for sender: Any?) -> FileTreeTransfer? {
        guard let paths = FileTreePasteboard.workspacePaths(in: commands.pasteboard, locator: locator) else { return nil }
        let directory = creationDirectory(for: sender)
        guard let items = FileTransferRules.items(paths, for: .copy, into: directory.path) else { return nil }
        return FileTreeTransfer(operation: .copy, items: items, directory: directory)
    }
}

// MARK: - ドラッグの元と先（データソース）

extension FileNavigatorViewController {
    /// ドラッグの 1 行分。ツリー内のドロップに使う専用の型と、ツリーの外へ出すためのファイル URL
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? FileTreeNode, nameEditing == nil else { return nil }
        return FileTreePasteboard.draggingItem(for: node.path, url: locator.fileURL(for: node.path))
    }

    /// ドロップ先を「フォルダの上」に付け替え、移動かコピーを返す。受け付けなければ空（強調しない）
    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: any NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard let transfer = proposedTransfer(for: info, proposedItem: item) else { return [] }
        // 並び順は名前で決まるので、行の間への挿入の印は出さず、フォルダ（ルートならアウトライン全体）を強調する
        let target: FileTreeNode? = transfer.directory === session.fileTree.root ? nil : transfer.directory
        outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return transfer.operation == .copy ? .copy : .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let transfer = proposedTransfer(for: info, proposedItem: item) else { return false }
        perform(transfer)
        return true
    }
}
