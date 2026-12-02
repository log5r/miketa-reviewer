/// 文書への 1 回の置き換え（設計書 8.3）。位置は UTF-16 単位。
///
/// `range` は置き換える前の文書での範囲、`replacementLength` は置き換えた後の長さである。
/// NSTextStorage の通知からは `init(editedRange:changeInLength:)` で作る。
public struct TextEdit: Sendable, Hashable {
    /// 置き換える前の文書で、置き換えた範囲
    public var range: Range<Int>
    /// 置き換えた後の長さ
    public var replacementLength: Int

    public init(range: Range<Int>, replacementLength: Int) {
        precondition(range.lowerBound >= 0 && replacementLength >= 0)
        self.range = range
        self.replacementLength = replacementLength
    }

    /// NSTextStorage の `editedRange`（置き換えた後の範囲）と `changeInLength` から作る。
    public init(editedRange: Range<Int>, changeInLength: Int) {
        self.init(
            range: editedRange.lowerBound..<(editedRange.upperBound - changeInLength),
            replacementLength: editedRange.count
        )
    }

    /// 置き換えた後の文書での範囲
    public var newRange: Range<Int> {
        range.lowerBound..<(range.lowerBound + replacementLength)
    }

    /// 長さの増減
    public var changeInLength: Int {
        replacementLength - range.count
    }

    /// この編集の後に `next` を行ったのと同じ結果になる、1 つの編集。
    ///
    /// 前のパースを待つ間に編集が重なったとき、まとめて 1 回の `reparse` に渡すために使う。
    /// 範囲は 2 つの編集を覆う最小の範囲になる。
    public func followed(by next: TextEdit) -> TextEdit {
        let start = min(range.lowerBound, next.range.lowerBound)
        // 前の編集の後の文書での位置を、前の編集の前の文書での位置に戻す（編集の範囲より後ろだけを使う）
        let oldEnd = max(range.upperBound, next.range.upperBound - changeInLength)
        // 前の編集の後の文書での、2 つの編集を覆う範囲の終わり
        let intermediateEnd = max(newRange.upperBound, next.range.upperBound)
        let newEnd = intermediateEnd + next.changeInLength
        return TextEdit(range: start..<oldEnd, replacementLength: newEnd - start)
    }
}
