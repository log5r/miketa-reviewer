import DiffCore
import Foundation

/// 差分ビューに渡す内容（T42。設計書 8.2）。比べる内容と、表示用の行（改行を含まない文字列）を持つ
nonisolated struct DiffViewContent: Sendable {
    /// ファイル見出し（ワークスペースの相対パスなど）
    var title: String
    var diff: FileDiff
    /// `diff.old` の行を復号したもの。行の数は `diff.old.lineCount` と同じ
    var oldLines: [String]
    var newLines: [String]

    init(title: String, diff: FileDiff, oldLines: [String], newLines: [String]) {
        precondition(oldLines.count == diff.old.lineCount && newLines.count == diff.new.lineCount)
        self.title = title
        self.diff = diff
        self.oldLines = oldLines
        self.newLines = newLines
    }

    /// UTF-8 の文字列 2 つから作る（テストと、復号済みの内容）。行は `DiffText` と同じく LF、CRLF、CR で分ける
    static func make(title: String, old: String, new: String, options: LineDiffOptions = .init()) async throws -> DiffViewContent {
        let oldText = DiffText(old)
        let newText = DiffText(new)
        let lines = try await LineDiffer.diff(from: oldText, to: newText, options: options)
        return DiffViewContent(
            title: title,
            diff: FileDiff(old: oldText, new: newText, lines: lines),
            oldLines: displayLines(of: oldText),
            newLines: displayLines(of: newText)
        )
    }

    /// UTF-8 のテキストの行を、改行を除いた文字列にする
    static func displayLines(of text: DiffText) -> [String] {
        (0..<text.lineCount).map { line in
            var bytes = text.bytes(ofLine: line)
            while let last = bytes.last, last == 0x0A || last == 0x0D {
                bytes = bytes.dropLast()
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// もっとも長い行の桁数（タブを `tabWidth` の倍数まで展開したもの）。横スクロールの範囲に使う
    func widestColumnCount(tabWidth: Int) -> Int {
        (oldLines + newLines).reduce(0) { max($0, Self.columnCount(of: $1, tabWidth: tabWidth)) }
    }

    static func columnCount(of line: String, tabWidth: Int) -> Int {
        let width = max(tabWidth, 1)
        var columns = 0
        for unit in line.utf16 {
            columns = unit == 0x09 ? (columns / width + 1) * width : columns + 1
        }
        return columns
    }
}
