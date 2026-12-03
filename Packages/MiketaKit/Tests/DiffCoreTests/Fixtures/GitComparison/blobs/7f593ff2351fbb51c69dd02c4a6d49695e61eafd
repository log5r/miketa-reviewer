import AppKit
import WorkspaceKit

// ファイル操作（作成、名前変更、複製、ゴミ箱。T14。仕様 FT-02、FT-06、NFR-06、設計書 2.5）。
//
// 操作は `WorkspaceSession` の入口に出し、ツリーへの反映は監視の経路に任せる。操作の結果の行（作った項目、
// 名前を変えた項目、複製）は、監視から届いたときに選ぶ。新規作成は、作ってから名前の編集を始める（Finder と同じ）。
// 確認と失敗の知らせは `FileCommandEnvironment.fileOperationPrompter` のシートで出す。

extension FileNavigatorViewController {
    /// ファイル操作を始められるか。シートが出ている間、前の操作の間、名前の編集の間は始めない
    var canStartFileOperation: Bool {
        fileOperationTask == nil && nameEditing == nil && view.window?.attachedSheet == nil
    }

    // MARK: - コマンド

    /// ファイル > 新規ファイル（⌘N）、コンテキストメニュー
    @objc func createFile(_ sender: Any?) {
        createItem(isDirectory: false, sender: sender)
    }

    /// ファイル > 新規フォルダ（⇧⌘N）、コンテキストメニュー
    @objc func createFolder(_ sender: Any?) {
        createItem(isDirectory: true, sender: sender)
    }

    /// ファイル > 名前を変更、コンテキストメニュー、ツリーの Return。対象が 1 つのときだけ、名前の編集を始める
    @objc func renameFileItem(_ sender: Any?) {
        let targets = targetNodes(for: sender)
        guard canStartFileOperation, targets.count == 1, let node = targets.first else { return }
        // コンテキストメニューで選択の外の行を対象にしたら、その行を選ぶ
        if !targets.elementsEqual(selectedNodes, by: ===) {
            outlineView.selectRowIndexes(IndexSet(integer: outlineView.row(forItem: node)), byExtendingSelection: false)
        }
        beginEditingName(of: node, text: node.name)
    }

    /// ファイル > 複製（⌘D）、コンテキストメニュー。同じフォルダに複製し、届いた複製の行を選ぶ
    @objc func duplicateFileItems(_ sender: Any?) {
        let paths = WorkspacePath.outermost(targetNodes(for: sender).map(\.path))
        guard canStartFileOperation, !paths.isEmpty else { return }
        let copyWord = FileOperationStrings.copyWord
        let generation = userSelectionGeneration
        runFileOperation { controller in
            var copies: [WorkspacePath] = []
            for path in paths {
                do {
                    copies.append(try await controller.session.duplicateItem(at: path, copyWord: copyWord))
                } catch {
                    controller.reveal(copies, editingName: false, generation: generation)
                    await controller.reportFailure(.duplicate, name: path.name, error: error)
                    return
                }
            }
            controller.reveal(copies, editingName: false, generation: generation)
        }
    }

    /// ファイル > ゴミ箱に入れる、コンテキストメニュー、ツリーの ⌘⌫。
    /// 確かめない。未保存の変更がある開いている文書にかかるときだけ確かめる（NFR-06）。親と子が両方あれば親だけを移す
    @objc func moveFileItemsToTrash(_ sender: Any?) {
        let paths = WorkspacePath.outermost(targetNodes(for: sender).map(\.path))
        guard canStartFileOperation, !paths.isEmpty else { return }
        runFileOperation { controller in
            let unsaved = await controller.session.unsavedDocuments(affectedBy: paths)
            if !unsaved.isEmpty {
                guard let window = controller.view.window else { return }
                let confirmed = await controller.commands.fileOperationPrompter.confirmMoveToTrash(
                    itemNames: paths.map(\.name), unsavedDocumentNames: unsaved.map(\.name), on: window
                )
                guard confirmed else { return }
            }
            for path in paths {
                do {
                    try await controller.session.trashItem(at: path)
                } catch {
                    await controller.reportFailure(.moveToTrash, name: path.name, error: error)
                    return
                }
            }
        }
    }

    // MARK: - 作成

    /// 作る場所。対象の先頭がフォルダならその中、ファイルならその親、対象がなければルート（設計書 2.5）
    func creationDirectory(for sender: Any?) -> FileTreeNode {
        let tree = session.fileTree
        guard let first = targetNodes(for: sender).first else { return tree.root }
        if first.isExpandable { return first }
        guard let parent = first.path.parent, let node = tree.node(at: parent) else { return tree.root }
        return node
    }

    private func createItem(isDirectory: Bool, sender: Any?) {
        guard canStartFileOperation else { return }
        let directory = creationDirectory(for: sender)
        // 閉じているフォルダの中に作るときは、モデルで展開する（ルートでは何もしない）
        session.fileTree.expand(directory)
        let directoryPath = directory.path
        let directoryName = directoryPath.isRoot ? session.rootURL.lastPathComponent : directory.name
        let name = isDirectory ? FileOperationStrings.untitledFolder : FileOperationStrings.untitledFile
        let generation = userSelectionGeneration
        runFileOperation { controller in
            do {
                let path = if isDirectory {
                    try await controller.session.createDirectory(preferredName: name, in: directoryPath)
                } else {
                    try await controller.session.createFile(preferredName: name, in: directoryPath)
                }
                controller.reveal([path], editingName: true, generation: generation)
            } catch {
                await controller.reportFailure(isDirectory ? .createFolder : .createFile, name: directoryName, error: error)
            }
        }
    }

    // MARK: - 名前の編集（設計書 2.5）

    /// `node` の行で名前の編集を始める。ファイルは拡張子の前、フォルダは全体を選ぶ。始められなければ false
    @discardableResult
    func beginEditingName(of node: FileTreeNode, text: String) -> Bool {
        guard nameEditing == nil else { return false }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return false }
        outlineView.scrollRowToVisible(row)
        guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileTreeCellView else { return false }
        cancelKeyboardSettling()
        let range = FileNameRules.baseNameRange(of: text, isDirectory: node.isExpandable)
        nameEditing = NameEditing(node: node, cell: cell)
        guard cell.beginEditingName(text, selecting: NSRange(location: range.lowerBound, length: range.count), delegate: self) else {
            nameEditing = nil
            return false
        }
        return true
    }

    /// 名前の編集を終える。`commit` が真で名前が変わっていれば、名前を変える。
    /// 空の名前と変わらない名前は、取り消しと同じく元の名前に戻す（Finder と同じ）
    func finishEditingName(commit: Bool) {
        guard let editing = nameEditing else { return }
        nameEditing = nil
        let text = editing.cell.editedName
        // 編集欄が最初の応答者のまま（Return、Tab、Esc）なら、ツリーに戻す。欄の外のクリックでは、クリックした先に任せる
        if editing.cell.hasFieldEditor {
            view.window?.makeFirstResponder(outlineView)
        }
        let original = editing.node.name
        let renames = commit && !text.isEmpty && text != original
        if editing.cell.isEditingName {
            editing.cell.endEditingName(displaying: renames ? text : original)
        }
        if reloadsAfterNameEditing {
            reloadsAfterNameEditing = false
            if outlineView.row(forItem: editing.node) >= 0 {
                outlineView.reloadItem(editing.node, reloadChildren: false)
            }
        }
        guard renames else { return }
        rename(editing.node, to: text)
    }

    private func rename(_ node: FileTreeNode, to newName: String) {
        let path = node.path
        let generation = userSelectionGeneration
        runFileOperation { controller in
            do {
                if let move = try await controller.session.renameItem(at: path, to: newName) {
                    controller.reveal([move.destination], editingName: false, generation: generation)
                }
            } catch {
                await controller.reportFailure(.rename, name: path.name, error: error)
                // 閉じたら、入力した名前のまま編集をやり直す。行がなければ元の名前の表示に戻す
                guard let current = controller.session.fileTree.node(at: path),
                      controller.outlineView.row(forItem: current) >= 0
                else { return }
                if !controller.beginEditingName(of: current, text: newName) {
                    controller.outlineView.reloadItem(current, reloadChildren: false)
                }
            }
        }
    }

    // MARK: - 操作の結果の行

    /// `paths` の行が届いたら選ぶ（名前の編集を始めるなら、1 つのとき）。操作の間に利用者が選択を変えていたら選ばない
    func reveal(_ paths: [WorkspacePath], editingName: Bool, generation: Int) {
        guard !paths.isEmpty, generation == userSelectionGeneration else { return }
        pendingReveal = PendingReveal(paths: paths, editsName: editingName && paths.count == 1)
        revealPendingRows()
    }

    /// 待っている項目の行がすべて届いていれば選ぶ。差の反映の後にも呼ぶ
    func revealPendingRows() {
        guard let pending = pendingReveal, nameEditing == nil else { return }
        let nodes = pending.paths.compactMap { session.fileTree.node(at: $0) }
        let rows = nodes.map(outlineView.row(forItem:))
        guard nodes.count == pending.paths.count, rows.allSatisfy({ $0 >= 0 }), let first = rows.min() else { return }
        pendingReveal = nil
        isRevealingPendingRows = true
        outlineView.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        isRevealingPendingRows = false
        outlineView.scrollRowToVisible(first)
        if pending.editsName, let node = nodes.first {
            beginEditingName(of: node, text: node.name)
        }
    }

    // MARK: - 実行と失敗の知らせ

    /// ファイル操作を 1 つ実行する。終わるまで、ほかのファイル操作を始めない
    private func runFileOperation(_ operation: @escaping @MainActor (FileNavigatorViewController) async -> Void) {
        fileOperationTask = Task { [weak self] in
            guard let self else { return }
            await operation(self)
            fileOperationTask = nil
        }
    }

    /// 失敗をウィンドウのシートで知らせ、閉じられるまで待つ
    func reportFailure(_ operation: FileOperationKind, name: String, error: any Error) async {
        guard let window = view.window else { return }
        let content = ErrorPresenter.content(forFileOperation: operation, name: name, error: error)
        await commands.fileOperationPrompter.reportFailure(content, on: window)
    }
}

// MARK: - 名前の欄のキー

extension FileNavigatorViewController: NSTextFieldDelegate {
    /// Return と Tab で確定し、Esc で取り消す（設計書 2.5）
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let editing = nameEditing, control === editing.cell.nameField else { return false }
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            finishEditingName(commit: false)
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
             #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            finishEditingName(commit: true)
            return true
        default:
            return false
        }
    }

    /// 欄の外のクリックなどで編集欄が最初の応答者でなくなったら、確定する
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let editing = nameEditing, (notification.object as? NSTextField) === editing.cell.nameField else { return }
        finishEditingName(commit: true)
    }
}
