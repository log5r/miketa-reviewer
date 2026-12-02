import Foundation
import Testing
import WorkspaceKit

/// NSMutableString で本文を持つ偽のバッファ。NSTextStorage と同じく、変化を文書に知らせる。
@MainActor
final class FakeTextBuffer: TextBuffer {
    private let storage: NSMutableString
    weak var document: TextDocument?

    init(_ text: String) {
        storage = NSMutableString(string: text)
    }

    var length: Int { storage.length }
    var string: String { storage as String }

    func substring(in range: Range<Int>) -> String {
        storage.substring(with: NSRange(range))
    }

    func replaceCharacters(in range: Range<Int>, with string: String) {
        storage.replaceCharacters(in: NSRange(range), with: string)
        let inserted = (string as NSString).length
        document?.bufferDidChange(
            editedRange: range.lowerBound..<(range.lowerBound + inserted),
            changeInLength: inserted - range.count
        )
    }

    /// `breakUndoCoalescing()` が呼ばれた回数
    private(set) var undoCoalescingBreaks = 0

    func breakUndoCoalescing() {
        undoCoalescingBreaks += 1
    }

    /// NSTextView の編集を模す: 文書の UndoManager に逆の操作を積んでから置き換える（アンドゥで戻り、リドゥでやり直せる）。
    /// `grouped` なら最上位のグループで包む（UndoManager の `groupsByEvent` は切ってから使う）
    func undoableReplace(_ range: Range<Int>, with string: String, grouped: Bool = true) {
        guard let undoManager = document?.undoManager else { return }
        undoManager.groupsByEvent = false
        if grouped { undoManager.beginUndoGrouping() }
        let old = substring(in: range)
        let newRange = range.lowerBound..<(range.lowerBound + (string as NSString).length)
        undoManager.registerUndo(withTarget: self) { buffer in
            buffer.undoableReplace(newRange, with: old, grouped: false)
        }
        replaceCharacters(in: range, with: string)
        if grouped { undoManager.endUndoGrouping() }
    }
}

@MainActor
struct TextDocumentTests {
    static let stamp = FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 0)

    static func makeDocument(_ bytes: [UInt8]) async throws -> (TextDocument, FakeTextBuffer) {
        let decoded = try await TextTestSupport.decodeText(bytes)
        let buffer = FakeTextBuffer(decoded.text)
        let document = TextDocument(
            decoded: decoded,
            diskFingerprint: DiskFingerprint(contents: Data(bytes), stamp: stamp),
            buffer: buffer
        )
        buffer.document = document
        return (document, buffer)
    }

    @Test func carriesDetectedProperties() async throws {
        let bytes: [UInt8] = [0x82, 0xA0, 0x0D, 0x0A, 0x09, 0x82, 0xA2, 0x0D, 0x0A, 0x82, 0xA4, 0x0A]
        let (document, _) = try await Self.makeDocument(bytes)
        #expect(document.format == TextFormat(encoding: .shiftJIS))
        #expect(document.roundTripsExactly)
        #expect(document.indentation == .tabs)
        #expect(document.lineEndingStatistics == LineEndingStatistics(lf: 1, crlf: 2))
        #expect(document.lineEndingStatistics.isMixed)
        #expect(document.newLineEnding == .crlf)
        #expect(document.diskFingerprint == DiskFingerprint(contents: Data(bytes), stamp: Self.stamp))
    }

    @Test func documentWithoutLineBreaksUsesLF() async throws {
        let (document, _) = try await Self.makeDocument(Array("single line".utf8))
        #expect(document.newLineEnding == .lf)
    }

    @Test func lineIndexFollowsBufferEdits() async throws {
        let (document, buffer) = try await Self.makeDocument(Array("a\r\nb\rc\nd".utf8))
        var random = SeededRandomNumberGenerator(seed: 9)
        let pieces = ["x", "\r", "\n", "\r\n", "日本"]
        for _ in 0..<500 {
            let lower = Int.random(in: 0...buffer.length, using: &random)
            let upper = Int.random(in: lower...min(buffer.length, lower + 4), using: &random)
            let inserted = (0..<Int.random(in: 0...3, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            buffer.replaceCharacters(in: lower..<upper, with: inserted)
            guard document.lineIndex == LineIndex(buffer.string) else {
                Issue.record("行頭の表がバッファと食い違った")
                return
            }
        }
    }

    @Test func newLineEndingFollowsMajorityAfterEdits() async throws {
        let (document, buffer) = try await Self.makeDocument(Array("a\nb\r\nc\r\n".utf8))
        #expect(document.newLineEnding == .crlf)
        buffer.replaceCharacters(in: 0..<0, with: "x\ny\n")
        #expect(document.newLineEnding == .lf)
    }

    @Test func coalescedEditIsApplied() async throws {
        // NSTextStorage が複数の編集をまとめて知らせる場合（editedRange が変化した範囲全体を覆う）
        let (document, buffer) = try await Self.makeDocument(Array("one\ntwo\nthree\n".utf8))
        let storageEdit = 2..<9   // 変化前の範囲
        let replacement = "X\r\nY"
        let before = buffer.string
        let after = TextTestSupport.replacing(storageEdit, in: before, with: replacement)
        // バッファを直接書き換えたあとで、まとめた範囲を知らせる
        buffer.document = nil
        buffer.replaceCharacters(in: 0..<buffer.length, with: after)
        let inserted = (replacement as NSString).length
        document.bufferDidChange(
            editedRange: storageEdit.lowerBound..<(storageEdit.lowerBound + inserted),
            changeInLength: inserted - storageEdit.count
        )
        #expect(document.lineIndex == LineIndex(after))
    }
}
