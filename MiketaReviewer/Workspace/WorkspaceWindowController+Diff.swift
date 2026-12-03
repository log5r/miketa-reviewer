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
            for await isDiff in Observations({ documents.selected?.kind == .diff }) {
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

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard item.action == #selector(toggleDiffLayout(_:)), let tab = editorTabs.selectedDiffTabViewController else { return false }
        return tab.validateToolbarItem(item)
    }
}
