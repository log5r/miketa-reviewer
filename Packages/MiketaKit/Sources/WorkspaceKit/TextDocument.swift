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
    /// 本文全体の写し。保存の写し（`TextDocument.makeSaveSnapshot()`）でメインアクターの外へ渡すので、
    /// 後の編集で変わらない値を返す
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
    /// 保存に使うエンコーディングと BOM の有無。変えるのは `changeFormat(to:)` だけ
    public private(set) var format: TextFormat
    /// 開いた（直前に読み込んだ）内容を `format` で書き戻すと、元のバイト列にそのまま戻るか（`DecodedText`）。
    /// false の間は、触れていない行の元のバイト列を保つための行の追跡を持つ。`changeFormat(to:)` の後は true
    public private(set) var roundTripsExactly: Bool
    /// インデントの種類。開いたときに判定する。判定できなければ nil（設定の既定に従う）
    public internal(set) var indentation: Indentation?
    /// ディスク上の指紋。開いたとき、保存の直後、再読み込みの後に記録する
    public internal(set) var diskFingerprint: DiskFingerprint
    /// 行頭オフセットの表。バッファの変化のたびに差分で更新する
    public private(set) var lineIndex: LineIndex

    /// 行の追跡。`roundTripsExactly` が false のときだけ持つ
    @ObservationIgnored private var preservation: LinePreservation?
    /// 写しを取ってから結果を知らされるまでの保存
    @ObservationIgnored private var pendingSave: PendingSave?
    @ObservationIgnored private var lastSnapshotID: UInt64 = 0

    private struct PendingSave {
        let id: UInt64
        /// 写しを取る前の追跡。失敗したときに戻す
        let previousPreservation: LinePreservation?
    }

    /// - Precondition: `buffer` の本文が `decoded.text` と同じであること
    public init(decoded: DecodedText, diskFingerprint: DiskFingerprint, buffer: any TextBuffer) {
        precondition(buffer.length == decoded.lineIndex.utf16Length, "バッファの長さが復号した内容と違う")
        self.buffer = buffer
        format = decoded.format
        roundTripsExactly = decoded.roundTripsExactly
        indentation = decoded.indentation
        self.diskFingerprint = diskFingerprint
        lineIndex = decoded.lineIndex
        preservation = Self.preservation(for: decoded)
    }

    private static func preservation(for decoded: DecodedText) -> LinePreservation? {
        guard !decoded.roundTripsExactly, let contents = decoded.originalContents else { return nil }
        return LinePreservation(base: contents, lineCount: decoded.lineIndex.lineCount)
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
        let inserted = Array(buffer.substring(in: editedRange).utf16)
        guard !oldRange.isEmpty || !inserted.isEmpty else { return }
        let replacement = lineIndex.applyReplacement(oldRange, units: inserted)
        preservation?.apply(replacement)
        assert(lineIndex.utf16Length == buffer.length, "行頭の表がバッファと食い違った")
    }

    // MARK: - 保存（設計書 8.1）

    /// 保存のための写しを取る。`TextSaveSnapshot.encode()` でバイト列を作ってホストで書き、
    /// 結果を `saveDidSucceed(_:writtenContents:stamp:)` か `saveDidFail(_:)` で知らせる。
    /// 写しの後の編集は、そのまま次の保存に反映される。
    ///
    /// - Precondition: 前の写しの結果を知らせ終えていること
    public func makeSaveSnapshot() -> TextSaveSnapshot {
        precondition(pendingSave == nil, "前の保存の結果を知らせていない")
        lastSnapshotID += 1
        let snapshot = TextSaveSnapshot(
            text: buffer.string,
            format: format,
            id: lastSnapshotID,
            lineIndex: lineIndex,
            preservation: preservation
        )
        assert(snapshot.text.utf16.count == lineIndex.utf16Length, "写しが行頭の表と食い違った")
        pendingSave = PendingSave(id: lastSnapshotID, previousPreservation: preservation)
        // 以後の編集は、写しの時点の行を基準にして追跡する（基準のバイト列は保存の結果で決まる）
        if let current = preservation {
            preservation = LinePreservation(base: current.base, lineCount: lineIndex.lineCount)
        }
        return snapshot
    }

    /// 写しから作ったバイト列を書けたことを知らせる。指紋を記録し直し、書いたバイト列を新しい基準にする
    /// （写しの時点の全行が触れていない状態になる。写しの後に触れた行は触れたまま）。
    ///
    /// - Parameters:
    ///   - writtenContents: `snapshot.encode()` が返したバイト列（書いたもの）
    ///   - stamp: 書いた後にホストが返したスタンプ
    public func saveDidSucceed(_ snapshot: TextSaveSnapshot, writtenContents: Data, stamp: FileStamp) {
        guard let pending = pendingSave, pending.id == snapshot.id else {
            preconditionFailure("取った写しと違う保存の結果が知らされた")
        }
        pendingSave = nil
        diskFingerprint = DiskFingerprint(contents: writtenContents, stamp: stamp)
        preservation?.base = writtenContents
    }

    /// 写しから作ったバイト列を書かなかった（表せない文字があった、キャンセルした）か、書けなかったことを知らせる。
    /// 追跡を写しの前の基準に戻す（写しの後の編集は保つ）。
    public func saveDidFail(_ snapshot: TextSaveSnapshot) {
        guard let pending = pendingSave, pending.id == snapshot.id else {
            preconditionFailure("取った写しと違う保存の結果が知らされた")
        }
        pendingSave = nil
        guard let previous = pending.previousPreservation, var current = preservation else { return }
        current.sources = current.sources.map { $0 >= 0 ? previous.sources[Int($0)] : LinePreservation.touched }
        current.base = previous.base
        preservation = current
    }

    /// 保存の形式を変える（表せない文字があったときの「UTF-8 で保存」）。以後は全体を新しい形式で符号化し、
    /// 行の追跡をやめる。
    ///
    /// - Precondition: 保存の途中（写しを取ってから結果を知らせるまで）でないこと
    public func changeFormat(to format: TextFormat) {
        precondition(pendingSave == nil, "保存の途中で形式を変えた")
        self.format = format
        roundTripsExactly = true
        preservation = nil
    }

    /// ディスクの内容を読み込み直した後で、形式、指紋、行頭の表、行の追跡を読み込んだ内容で初期化する（T13）。
    /// バッファは先に `decoded.text` にしておく（アンドゥできる編集として置き換えてよい）。
    ///
    /// - Precondition: バッファの本文が `decoded.text` と同じで、保存の途中でないこと
    public func resetToDisk(decoded: DecodedText, diskFingerprint: DiskFingerprint) {
        precondition(pendingSave == nil, "保存の途中で読み込み直した")
        precondition(buffer.length == decoded.lineIndex.utf16Length, "バッファの長さが読み込んだ内容と違う")
        format = decoded.format
        roundTripsExactly = decoded.roundTripsExactly
        indentation = decoded.indentation
        self.diskFingerprint = diskFingerprint
        lineIndex = decoded.lineIndex
        preservation = Self.preservation(for: decoded)
    }
}
