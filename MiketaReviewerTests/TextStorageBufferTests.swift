import AppKit
import Foundation
@testable import MiketaReviewer
import Observation
import Synchronization
import Testing
import WorkspaceKit

/// textStorage による `TextBuffer` の実装と、文書との接続（設計書 8.1）。
@MainActor
struct TextStorageBufferTests {
    private func buffer(of document: TextDocument) throws -> TextStorageBuffer {
        try #require(document.buffer as? TextStorageBuffer)
    }

    @Test func documentAndBufferAreLinked() async throws {
        let document = try await EditorTestSupport.makeDocument("a\r\nb\r\n")
        let buffer = try buffer(of: document)
        #expect(buffer.document === document)
        #expect(buffer.length == 6)
        #expect(buffer.string == "a\r\nb\r\n")
        #expect(buffer.substring(in: 1..<3) == "\r\n")
        #expect(document.newLineEnding == .crlf)
    }

    /// 文書がバッファを強く持ち、バッファは文書を弱く持つ
    @Test func bufferHoldsTheDocumentWeakly() async throws {
        var document: TextDocument? = try await EditorTestSupport.makeDocument("a")
        let buffer = try buffer(of: try #require(document))
        weak let weakDocument = document
        document = nil
        #expect(weakDocument == nil)
        #expect(buffer.document == nil)
        // 文書がなくても書き換えられる
        buffer.replaceCharacters(in: 0..<1, with: "b")
        #expect(buffer.string == "b")
    }

    /// textStorage を直接書き換えても、`TextBuffer` から書き換えても、行頭の表が本文と一致する
    @Test func characterEditsUpdateTheLineIndex() async throws {
        let document = try await EditorTestSupport.makeDocument("one\ntwo\nthree")
        let buffer = try buffer(of: document)

        buffer.textStorage.replaceCharacters(in: NSRange(location: 3, length: 1), with: "\r\n")
        #expect(document.lineIndex == LineIndex(buffer.string))

        buffer.replaceCharacters(in: 0..<0, with: "zero\r")
        #expect(document.lineIndex == LineIndex(buffer.string))
        #expect(document.lineIndex.lineCount == 4)

        // beginEditing／endEditing でまとめた複数の変更
        buffer.textStorage.beginEditing()
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 4), with: "")
        buffer.textStorage.replaceCharacters(in: NSRange(location: 3, length: 0), with: "\n\n")
        buffer.textStorage.endEditing()
        #expect(document.lineIndex == LineIndex(buffer.string))
    }

    /// 属性だけの変化（ハイライト、フォント）では文書に知らせない
    @Test func attributeOnlyChangesDoNotNotifyTheDocument() async throws {
        let document = try await EditorTestSupport.makeDocument("let a = 1\nlet b = 2\n")
        let buffer = try buffer(of: document)

        let notified = ChangeFlag()
        withObservationTracking {
            _ = document.lineIndex
        } onChange: {
            notified.set()
        }
        buffer.textStorage.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: 3))
        EditorTextStyle(font: .systemFont(ofSize: 20), tabWidth: 2).apply(to: buffer.textStorage, previous: nil)
        #expect(!notified.isSet)

        buffer.replaceCharacters(in: 0..<0, with: "x")
        #expect(notified.isSet)
    }
}

/// 変化の通知を受けたかの印（通知はどのスレッドからでも届きうる）
private final class ChangeFlag: Sendable {
    private let value = Mutex(false)

    func set() {
        value.withLock { $0 = true }
    }

    var isSet: Bool {
        value.withLock { $0 }
    }
}
