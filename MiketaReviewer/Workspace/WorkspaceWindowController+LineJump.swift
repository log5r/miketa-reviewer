import AppKit

/// 編集 > 検索 > 行へ移動…（⌘L。仕様 ED-03、設計書 2.3）。
///
/// フォーカスがツリーにあっても届くように、ウィンドウの段で受け、選択中のタブのエディタへ渡す（設計書 2.5）。
/// 入力は `LineJumpSheetController` のシートで受ける。
extension WorkspaceWindowController {
    /// 行へ移動の入力のシートを出す
    @objc func jumpToLine(_ sender: Any?) {
        guard let window, window.attachedSheet == nil, let textView = lineJumpTextView, let lineCount = textView.lineCount else {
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

    /// 行へ移動の対象: 選択中のタブが出しているエディタ。案内（バイナリなど）、読み込み中、タブなしなら nil
    var lineJumpTextView: CodeTextView? {
        guard let controller = editorTabs.selectedDocumentViewController, controller.presentation == .editor,
              let textView = controller.editor?.textView, textView.document != nil else { return nil }
        return textView
    }

    /// 行へ移動できるか（エディタがあり、ほかのシートを出していない）
    var canJumpToLine: Bool {
        lineJumpTextView != nil && window?.attachedSheet == nil
    }

    /// `textView` の行（0 始まり）の先頭へ移り、エディタを最初の応答者にする。
    /// シートを出している間にタブが替わってエディタがウィンドウから外れていたら、何もしない
    func moveInsertionPoint(of textView: CodeTextView, toLine line: Int) {
        guard let window, textView.window === window else { return }
        textView.moveInsertionPoint(toLine: line)
        window.makeFirstResponder(textView)
    }
}
