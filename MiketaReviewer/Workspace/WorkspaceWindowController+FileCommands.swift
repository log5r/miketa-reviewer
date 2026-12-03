import AppKit

/// ウィンドウの段で受けるファイルのコマンド（T14。仕様 FT-02、設計書 2.5。計画 8.3 の G49）。
///
/// 「新規ファイル」（⌘N）と「新規フォルダ」（⇧⌘N）は、フォーカスがツリーの外（エディタなど）にあっても効く（Xcode と同じ）。
/// ツリーが応答者チェーンにあればツリー（`FileNavigatorViewController`）が先に受けるので、ここに届くのはそれ以外のとき。
/// T19 の検索のコマンドと同じく、応答者チェーンの最後のウィンドウのコントローラが受けて、ファイルのナビゲータへ渡す。
/// 作る場所はツリーの選択に従う。サイドバーが隠れていれば出してから作る（名前の編集でフォーカスはツリーへ移る）。
///
/// 「名前を変更」「複製」「ゴミ箱に入れる」は選択中の行に対する操作なので、ここでは受けない。
extension WorkspaceWindowController {
    /// ファイル > 新規ファイル（⌘N）。フォーカスがツリーの外にあるときだけここに届く
    @objc func createFile(_ sender: Any?) {
        createFileItem(isDirectory: false)
    }

    /// ファイル > 新規フォルダ（⇧⌘N）。フォーカスがツリーの外にあるときだけここに届く
    @objc func createFolder(_ sender: Any?) {
        createFileItem(isDirectory: true)
    }

    /// 新規ファイル・新規フォルダをウィンドウの段で受けられるか。
    ///
    /// キーウィンドウ（`keyWindow`）がこのウィンドウのときだけ（クイックオープンや Quick Look のパネルがキーの間も
    /// 応答者チェーンはこのウィンドウをたどるため）。さらにナビゲータの `canStartFileOperation`（シート、前の操作、
    /// 名前の編集の間は無効）に従う
    func canCreateFileItem(keyWindow: NSWindow?) -> Bool {
        guard let window, keyWindow === window,
              let navigator = splitViewController.navigatorViewController.fileNavigator
        else { return false }
        return navigator.canStartFileOperation
    }

    /// ファイルのナビゲータを出し（サイドバーが隠れていれば出す）、そこで作る
    private func createFileItem(isDirectory: Bool) {
        guard let navigator = splitViewController.navigatorViewController.showFileNavigator(),
              navigator.canStartFileOperation
        else {
            NSSound.beep()
            return
        }
        let sidebar = splitViewController.navigatorItem
        if sidebar.isCollapsed {
            sidebar.isCollapsed = false
        }
        // 送り手を渡さない（ツリーのコンテキストメニューからではない）ので、作る場所はツリーの選択に従う
        if isDirectory {
            navigator.createFolder(nil)
        } else {
            navigator.createFile(nil)
        }
    }
}
