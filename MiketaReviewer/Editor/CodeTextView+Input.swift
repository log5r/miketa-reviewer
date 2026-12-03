import AppKit
import WorkspaceKit

/// 入力の扱い: 新しい改行を文書の多数派の改行コードにする、改行時の自動インデント、Tab キー（仕様 ED-02、ED-05）。
///
/// IME の変換中（marked text がある間）の Return と Tab は、変換の確定や候補の操作で、入力メソッドが受け取る。
/// そのため `insertNewline(_:)` と `insertTab(_:)`（キー操作のコマンドの経路）は変換中には呼ばれないが、
/// 念のため変換中は標準の動作に任せる。確定した文字列は `insertText(_:replacementRange:)` に届き、
/// そこでは改行コードをそろえるだけで、変換の文字列に手を加えない。
extension CodeTextView {
    /// 新しく入力する改行（文書がなければ LF）
    var newLineEnding: LineEnding {
        document?.newLineEnding ?? .lf
    }

    /// Tab キーと自動インデントに使うインデント。判定できない文書は設定のタブ幅のスペース
    var effectiveIndentation: Indentation {
        switch document?.indentation {
        case .tabs:
            return .tabs
        case .spaces(let width):
            return .spaces(width: width ?? textStyle.tabWidth)
        case nil:
            return .spaces(width: textStyle.tabWidth)
        }
    }

    // MARK: - 文字の入力

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard document != nil else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        guard TextInputRules.needsNormalization(text, to: newLineEnding) else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        super.insertText(TextInputRules.normalizingLineEndings(text, to: newLineEnding), replacementRange: replacementRange)
    }

    // MARK: - 改行と自動インデント

    /// Return。多数派の改行コードと、挿入位置の行のインデント（行頭から挿入位置までの空白）を入れる。
    /// 選択があるときは選択を置き換え、選択の始まりの行のインデントを引き継ぐ
    override func insertNewline(_ sender: Any?) {
        guard let document, !hasMarkedText(), selectedRanges.count == 1 else {
            super.insertNewline(sender)
            return
        }
        let selection = selectedRange()
        let lineIndex = document.lineIndex
        let lineStart = lineIndex.lineStart(lineIndex.line(containing: selection.location))
        let prefix = document.buffer.substring(in: lineStart..<selection.location)
        let indentation = TextInputRules.leadingIndentation(of: prefix)
        insertText(newLineEnding.string + indentation, replacementRange: selection)
    }

    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        insertNewline(sender)
    }

    /// 行区切り（U+2028）と段落区切り（U+2029）は `LineIndex` の行の区切りではないので、通常の改行にする
    override func insertLineBreak(_ sender: Any?) {
        insertNewline(sender)
    }

    override func insertParagraphSeparator(_ sender: Any?) {
        insertNewline(sender)
    }

    // MARK: - Tab キー

    /// Tab。タブでインデントする文書はタブ、スペースの文書は次のインデント位置までのスペースを入れる
    override func insertTab(_ sender: Any?) {
        guard let document, !hasMarkedText(), selectedRanges.count == 1 else {
            super.insertTab(sender)
            return
        }
        let selection = selectedRange()
        let lineIndex = document.lineIndex
        let lineStart = lineIndex.lineStart(lineIndex.line(containing: selection.location))
        let prefix = document.buffer.substring(in: lineStart..<selection.location)
        let column = TextInputRules.column(of: prefix, tabWidth: textStyle.tabWidth)
        insertText(TextInputRules.tabInsertion(for: effectiveIndentation, column: column), replacementRange: selection)
    }

    override func insertTabIgnoringFieldEditor(_ sender: Any?) {
        insertTab(sender)
    }

    // MARK: - ペーストとドロップ（計画 8 章 E2）

    /// 読み込むのはプレーンテキストだけにする（リッチテキスト、ファイル、色などは受け付けない）
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// ペースト、ドロップ、サービスで入る文字列の改行を、文書の多数派の改行コードにそろえる。
    ///
    /// そろえた文字列を一時的なペーストボードに載せて標準の処理に渡すので、選択の置き換え、ドラッグでの移動、
    /// アンドゥ（1 回で貼り付け全体が戻る）は標準のまま働く。
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard document != nil, type == .string, let text = pboard.string(forType: .string),
              TextInputRules.needsNormalization(text, to: newLineEnding) else {
            return super.readSelection(from: pboard, type: type)
        }
        let normalized = NSPasteboard.withUniqueName()
        defer { normalized.releaseGlobally() }
        normalized.declareTypes([.string], owner: nil)
        normalized.setString(TextInputRules.normalizingLineEndings(text, to: newLineEnding), forType: .string)
        return super.readSelection(from: normalized, type: .string)
    }
}
