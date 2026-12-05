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
    ///
    /// - Parameter column: 行の中の位置（0 始まり。UTF-16 の単位）。行の長さに収める。nil なら行の先頭（会話のファイルの参照。T65）
    func moveInsertionPoint(toLine line: Int, column: Int? = nil) {
        guard let lineIndex = document?.lineIndex else { return }
        let clamped = min(max(line, 0), lineIndex.lineCount - 1)
        let range = lineIndex.range(ofLine: clamped)
        let offset = min(max(column ?? 0, 0), range.count)
        setSelectedRange(NSRange(location: range.lowerBound + offset, length: 0))
        engine.scrollToLine(clamped)
    }
}
