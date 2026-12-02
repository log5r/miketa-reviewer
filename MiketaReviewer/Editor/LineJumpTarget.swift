import Foundation

/// 行へ移動（仕様 ED-03、設計書 2.3）の入力を解釈した結果。ビューに依存しない純粋な関数にしてある。
///
/// - 前後の空白（改行を含む）を除き、全角の数字は半角として読む
/// - 1 以上の 10 進の整数で、文書の行数以下のときだけ受け付ける。行は 1 始まりで、`LineIndex` の行
///   （CR、LF、CRLF のどれも区切り）に当たる
/// - 空、数字以外（符号、小数、「行:列」を含む）は受け付けない。「行:列」は仕様にないので行だけを受ける
nonisolated enum LineJumpTarget: Equatable {
    /// 移動する行（0 始まり。`LineIndex` の行）
    case line(Int)
    /// 何も入力されていない
    case empty
    /// 行番号として読めない
    case invalid
    /// 行番号だが、1 から行数までの範囲にない
    case outOfRange

    /// `text` を、行数が `lineCount` の文書の行番号として解釈する
    static func parse(_ text: String, lineCount: Int) -> LineJumpTarget {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        var digits = ""
        for scalar in trimmed.unicodeScalars {
            switch scalar.value {
            case 0x30...0x39:
                digits.unicodeScalars.append(scalar)
            case 0xFF10...0xFF19:
                // 全角の数字（日本語の入力のまま打った場合）
                digits.unicodeScalars.append(Unicode.Scalar(scalar.value - 0xFF10 + 0x30)!)
            default:
                return .invalid
            }
        }
        guard let number = Int(digits) else {
            // 数字だけだが Int に収まらない
            return .outOfRange
        }
        guard number >= 1, number <= lineCount else { return .outOfRange }
        return .line(number - 1)
    }
}
