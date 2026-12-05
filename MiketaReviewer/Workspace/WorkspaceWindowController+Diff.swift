import AppKit
import DiffCore
import WorkspaceKit

/// 差分のタブとウィンドウ（T43。設計書 2.5 の「差分のタブ」、8.2 のコマンド）
extension WorkspaceWindowController: NSToolbarItemValidation {
    /// 選択中のタブが差分のタブの間だけ、ツールバーの「差分のレイアウト」を出す。購読はウィンドウを閉じるときに止める
    func observeSelectedDiffTab() {
        guard diffTabObservation == nil else { return }
        let documents = session.documents
        diffTabObservation = Task { [weak self] in
            for await isDiff in Observations({ documents.selected?.kind.showsDiff ?? false }) {
                guard let self else { return }
                self.toolbar.setDiffLayoutItemVisible(isDiff)
            }
        }
    }

    /// 表示メニューとツールバーの「差分のレイアウト」。フォーカスが差分ビューの外（ナビゲータなど）にあるときに、
    /// 選択中の差分のタブへ渡す（フォーカスが差分ビューにあれば、差分ビューが先に受ける）
    @objc func toggleDiffLayout(_ sender: Any?) {
        editorTabs.selectedDiffTabViewController?.toggleDiffLayout(sender)
    }

    func validateDiffLayoutItem(_ menuItem: NSMenuItem) -> Bool {
        guard let tab = editorTabs.selectedDiffTabViewController else {
            menuItem.title = DiffPresentation.toggleLayoutTitle(current: .sideBySide)
            return false
        }
        return tab.validateMenuItem(menuItem)
    }

    // MARK: - 次・前の変更とファイル（T45。仕様 DF-06。設計書 8.2 の「移動、選択、コピー、検索」）

    /// 表示 > 次の変更。ファイルの最後の変更の次は、次のファイルの最初の変更
    @objc func showNextChange(_ sender: Any?) {
        moveToChange(.next)
    }

    /// 表示 > 前の変更。ファイルの最初の変更の前は、前のファイルの最後の変更
    @objc func showPreviousChange(_ sender: Any?) {
        moveToChange(.previous)
    }

    /// 表示 > 次のファイル。最初の変更を見せる
    @objc func showNextChangedFile(_ sender: Any?) {
        moveToChangedFile(.next, landing: .first)
    }

    /// 表示 > 前のファイル。最初の変更を見せる
    @objc func showPreviousChangedFile(_ sender: Any?) {
        moveToChangedFile(.previous, landing: .first)
    }

    func moveToChange(_ direction: DiffNavigationDirection) {
        guard let tab = editorTabs.selectedDiffTabViewController else {
            NSSound.beep()
            return
        }
        switch tab.moveToChange(direction) {
        case true?:
            return
        case false?:
            moveToChangedFile(direction, landing: direction == .next ? .first : .last)
        case nil:
            NSSound.beep()
        }
    }

    /// 選択中の差分のタブの、「変更」ナビゲータの並びで次・前の項目
    func adjacentChangedItem(_ direction: DiffNavigationDirection) -> ChangeItem? {
        // ディスクとの比較のタブ（T51）は比較対象を持たず、「変更」ナビゲータの並びにない
        guard let document = session.documents.selected, let comparison = document.diff?.comparison,
              case .list(let list, _) = ChangesNavigatorViewController.content(of: session.repository) else { return nil }
        return list.item(adjacentTo: document.diffLocation, comparison: comparison, direction: direction)
    }

    /// 次・前のファイルの差分をプレビューで開き（グループの既定の比較対象）、ナビゲータの行も選ぶ。差分を出したら `landing` の変更を見せる
    func moveToChangedFile(_ direction: DiffNavigationDirection, landing: DiffViewController.ChangeLanding) {
        if let target = adjacentTurnChange(direction) {
            moveToTurnChange(target, landing: landing)
            return
        }
        guard editorTabs.selectedDiffTabViewController != nil, session.documents.selected?.kind != .turnChange,
              let item = adjacentChangedItem(direction),
              let location = item.diffLocation else {
            NSSound.beep()
            return
        }
        let document = session.documents.openDiff(location, comparison: .default(for: item.group), presentation: .preview)
        editorTabs.applyModelChanges()
        editorTabs.diffTabViewController(for: document)?.revealChange(landing)
        splitViewController.navigatorViewController.changesNavigator?.selectItem(item.id)
    }

    func canMoveToChange(_ direction: DiffNavigationDirection) -> Bool {
        guard let tab = editorTabs.selectedDiffTabViewController, let inFile = tab.canMoveToChange(direction) else { return false }
        return inFile || hasAdjacentFile(direction)
    }

    func canMoveToChangedFile(_ direction: DiffNavigationDirection) -> Bool {
        editorTabs.selectedDiffTabViewController != nil && hasAdjacentFile(direction)
    }

    private func hasAdjacentFile(_ direction: DiffNavigationDirection) -> Bool {
        if session.documents.selected?.kind == .turnChange {
            return adjacentTurnChange(direction) != nil
        }
        return adjacentChangedItem(direction) != nil
    }

    // MARK: - ターンの差分のタブ（T70。DF-06）

    /// 選択中のターンの差分のタブの、そのターンのファイルの並びで次・前のファイルの同じ比較。端か、ターンの差分のタブでなければ nil
    func adjacentTurnChange(_ direction: DiffNavigationDirection) -> TurnChangeTarget? {
        guard let target = session.documents.selected?.turnChange, let file = target.adjacentFile(direction) else { return nil }
        return target.with(file: file)
    }

    /// ターンの差分のタブをプレビューで開き、差分を出したら `landing` の変更を見せる
    private func moveToTurnChange(_ target: TurnChangeTarget, landing: DiffViewController.ChangeLanding) {
        guard let document = session.documents.openTurnChange(target, presentation: .preview) else {
            NSSound.beep()
            return
        }
        editorTabs.applyModelChanges()
        editorTabs.diffTabViewController(for: document)?.revealChange(landing)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard item.action == #selector(toggleDiffLayout(_:)), let tab = editorTabs.selectedDiffTabViewController else { return false }
        return tab.validateToolbarItem(item)
    }
}
