import AppKit
import WorkspaceKit

/// 行へ移動（仕様 ED-03、設計書 2.3）。入力を受けるシートとメニューの受け手はワークスペースのウィンドウにあり、
/// ここは移動そのものだけを持つ。
extension CodeTextView {
    /// 文書の行数。文書がなければ nil
    var lineCount: Int? {
        document?.lineIndex.lineCount
    }

    /// 行（0 始まり。`LineIndex` の行）の先頭に挿入位置を置き、見える位置へスクロールする。範囲外の行は最初か最後の行に収める。
    ///
    /// スクロールは `TextEngineAdapter.scrollToLine(_:)` に任せ、表示範囲の外のレイアウトを強制しない（設計書 8.1）。
    /// フォーカスは変えない（呼ぶ側がエディタを最初の応答者にする）。
    func moveInsertionPoint(toLine line: Int) {
        guard let lineIndex = document?.lineIndex else { return }
        let clamped = min(max(line, 0), lineIndex.lineCount - 1)
        setSelectedRange(NSRange(location: lineIndex.lineStart(clamped), length: 0))
        engine.scrollToLine(clamped)
    }
}
