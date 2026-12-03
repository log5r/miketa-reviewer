import Foundation
import Observation

/// 文書の本文を持つバッファ（設計書 8.1）。アプリが textStorage で実装する（T10）。
///
/// 位置と範囲は UTF-16 単位。実装は、文字が変わるたびに（属性だけの変化を除く）、変化を
/// `TextDocument.bufferDidChange(editedRange:changeInLength:)` に知らせる。`replaceCharacters(in:with:)`
/// による変化も同じ経路で知らせる。
@MainActor
public protocol TextBuffer: AnyObject {
    /// 本文の長さ（UTF-16 単位）
    var length: Int { get }
    /// 本文全体の写し。保存などでメインアクターの外へ渡す
    var string: String { get }
    /// UTF-16 範囲の部分文字列
    func substring(in range: Range<Int>) -> String
    /// UTF-16 範囲を置き換える
    func replaceCharacters(in range: Range<Int>, with string: String)
}

/// テキスト文書のモデル（設計書 8.1）。エンコーディング、BOM、改行コード、インデントの種類、
/// ディスク上の指紋と、行頭オフセットの表を持つ。本文は持たず、`TextBuffer` 越しに読み書きする。
///
/// ファイルを開く流れ: ホストが読んだ `Data` を `TextFileDecoder.decode(_:)` で判定・復号し、
/// アプリが `DecodedText.text` でバッファを作ってから、この型を作る。
@MainActor
@Observable
public final class TextDocument {
    /// 本文のバッファ
    @ObservationIgnored public let buffer: any TextBuffer
    /// 保存に使うエンコーディングと BOM の有無
    public internal(set) var format: TextFormat
    /// 開いた時点の内容を `format` で書き戻すと、元のバイト列にそのまま戻るか（`DecodedText`）
    public internal(set) var roundTripsExactly: Bool
    /// インデントの種類。開いたときに判定する。判定できなければ nil（設定の既定に従う）
    public internal(set) var indentation: Indentation?
    /// ディスク上の指紋。開いたとき（と、保存の直後）に記録する
    public internal(set) var diskFingerprint: DiskFingerprint
    /// 行頭オフセットの表。バッファの変化のたびに差分で更新する
    public private(set) var lineIndex: LineIndex

    /// - Precondition: `buffer` の本文が `decoded.text` と同じであること
    public init(decoded: DecodedText, diskFingerprint: DiskFingerprint, buffer: any TextBuffer) {
        precondition(buffer.length == decoded.lineIndex.utf16Length, "バッファの長さが復号した内容と違う")
        self.buffer = buffer
        format = decoded.format
        roundTripsExactly = decoded.roundTripsExactly
        indentation = decoded.indentation
        self.diskFingerprint = diskFingerprint
        lineIndex = decoded.lineIndex
    }

    /// 改行コードごとの数。多数派と混在の判定に使う
    public var lineEndingStatistics: LineEndingStatistics {
        lineIndex.lineEndingStatistics
    }

    /// 新しく入力する改行に使う改行コード（多数派。改行がない文書は LF。仕様 ED-05）
    public var newLineEnding: LineEnding {
        lineEndingStatistics.dominant ?? .lf
    }

    /// バッファの文字が変わったことを知らせる。値は NSTextStorage の `editedRange` と `changeInLength` と同じ意味
    /// （`editedRange` は変化後の本文での範囲）。
    public func bufferDidChange(editedRange: Range<Int>, changeInLength: Int) {
        let oldRange = editedRange.lowerBound..<(editedRange.upperBound - changeInLength)
        lineIndex.replace(oldRange, with: buffer.substring(in: editedRange))
        assert(lineIndex.utf16Length == buffer.length, "行頭の表がバッファと食い違った")
    }
}
