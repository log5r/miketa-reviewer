import AppKit

/// ウィンドウの段で受けるエディタのコマンド（T19。仕様 ED-03、設計書 2.3）。
///
/// フォーカスがツリーにあっても届くように、応答者チェーンの最後（ウィンドウのコントローラ）で受け、選択中のタブの
/// エディタへ渡す（設計書 2.5）。ファイルを開いた直後はフォーカスがツリーに残る（計画 8.3 の G24）ため。
/// - 編集 > 検索 の検索の項目（`performTextFinderAction(_:)`）: 最初の応答者がテキスト入力ならそちらが先に受けるので、
///   ここに届くのはそれ以外のとき。エディタを最初の応答者にしてから、同じ項目をテキストビューへ送る
/// - 行へ移動…（⌘L）: 入力は `LineJumpSheetController` のシートで受ける
///
/// 「選択部分へジャンプ」（`centerSelectionInVisibleArea(_:)`）はここで受けない。フォーカスのあるビューの選択を見せる
/// 標準のアクションで、ツリーにフォーカスがあるときにエディタの選択へ飛ぶと、見ている選択と違うものを動かすため。
extension WorkspaceWindowController {
    /// 選択中のタブが出しているエディタ。案内（バイナリなど）、読み込み中、タブなしなら nil
    var selectedEditorTextView: CodeTextView? {
        guard let controller = editorTabs.selectedDocumentViewController, controller.presentation == .editor,
              let textView = controller.editor?.textView, textView.document != nil else { return nil }
        return textView
    }

    /// エディタのコマンドを受けられるエディタ。ウィンドウにシートが出ているときは nil
    private var commandTargetTextView: CodeTextView? {
        guard let window, window.attachedSheet == nil else { return nil }
        return selectedEditorTextView
    }

    // MARK: - 検索（ED-03）

    /// 選択中の差分のタブが出している差分ビュー。ウィンドウにシートが出ているときは nil（T45）
    private var commandTargetDiffView: DiffViewController? {
        guard let window, window.attachedSheet == nil else { return nil }
        return editorTabs.selectedDiffTabViewController?.visibleDiffViewController
    }

    /// 編集 > 検索 の検索の項目。最初の応答者にテキスト入力（と差分ビュー）がないときだけここに届く。
    /// エディタを最初の応答者にしてから、同じ項目（タグに `NSTextFinder.Action`）をテキストビューへ送る。
    /// 選択中のタブが差分のタブなら、差分の表を最初の応答者にしてから差分ビューへ送る（T45）
    override func performTextFinderAction(_ sender: Any?) {
        if let window, let diffView = commandTargetDiffView {
            window.makeFirstResponder(diffView.tableView)
            diffView.performTextFinderAction(sender)
            return
        }
        guard let window, let textView = commandTargetTextView else {
            NSSound.beep()
            return
        }
        window.makeFirstResponder(textView)
        textView.performTextFinderAction(sender)
    }

    /// 検索の項目の有効・無効。エディタがあれば、そのテキストビューの標準の検証の結果に従う
    func validateTextFinderItem(_ menuItem: NSMenuItem) -> Bool {
        if let diffView = commandTargetDiffView {
            return diffView.validateMenuItem(menuItem)
        }
        guard let textView = commandTargetTextView else { return false }
        return textView.validateMenuItem(menuItem)
    }

    // MARK: - 行へ移動（ED-03）

    /// 行へ移動の入力のシートを出す
    @objc func jumpToLine(_ sender: Any?) {
        guard let window, let textView = commandTargetTextView, let lineCount = textView.lineCount else {
            NSSound.beep()
            return
        }
        let sheet = LineJumpSheetController(lineCount: lineCount, currentLine: textView.insertionPointLine)
        guard let sheetWindow = sheet.window else { return }
        window.beginSheet(sheetWindow) { [weak self, weak textView] response in
            // シートを閉じるまで controller を保つ
            guard response == .OK, let line = sheet.chosenLine, let self, let textView else { return }
            self.moveInsertionPoint(of: textView, toLine: line)
        }
    }

    /// 行へ移動できるか（エディタがあり、ほかのシートを出していない）
    var canJumpToLine: Bool {
        commandTargetTextView != nil
    }

    /// `textView` の行（0 始まり）の先頭へ移り、エディタを最初の応答者にする。
    /// シートを出している間にタブが替わってエディタがウィンドウから外れていたら、何もしない
    func moveInsertionPoint(of textView: CodeTextView, toLine line: Int) {
        guard let window, textView.window === window else { return }
        textView.moveInsertionPoint(toLine: line)
        window.makeFirstResponder(textView)
    }
}
