import AppKit
import Foundation
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// シンタックスハイライトのテストの手助け。
@MainActor
enum SyntaxHighlightTestSupport {
    /// `text` を表示したエディタと、その文書のハイライト
    static func makeHighlightedEditor(
        _ text: String,
        language: LanguageID? = .swift,
        highlighter: any SyntaxHighlighting = SyntaxHighlighter(),
        size: NSSize = NSSize(width: 600, height: 400),
        maximumPaintLength: Int? = nil
    ) async throws -> (EditorFixture, SyntaxHighlightController) {
        let fixture = try await EditorTestSupport.makeEditor(text, size: size)
        fixture.editor.layoutSubtreeIfNeeded()
        let controller = SyntaxHighlightController(
            textView: fixture.textView, document: fixture.document, language: language, highlighter: highlighter
        )
        if let maximumPaintLength { controller.maximumPaintLength = maximumPaintLength }
        return (fixture, controller)
    }

    /// 本文の `offset` の前景色
    static func color(at offset: Int, in textView: NSTextView) -> NSColor? {
        textView.textStorage?.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor
    }

    /// `substring` の最初の文字の前景色が、テーマの `kind` の色（nil なら本文の色）か
    static func hasColor(of kind: TokenKind?, _ substring: String, in textView: NSTextView, occurrence: Int = 0) -> Bool {
        guard let offset = offset(of: substring, in: textView.string, occurrence: occurrence) else { return false }
        guard let color = color(at: offset, in: textView) else { return false }
        guard let kind, let expected = SyntaxTheme.standard.color(for: kind) else { return color == NSColor.textColor }
        return color === expected
    }

    /// `substring` の `occurrence` 番目（0 始まり）の位置（UTF-16）
    static func offset(of substring: String, in text: String, occurrence: Int = 0) -> Int? {
        let string = text as NSString
        var searchRange = NSRange(location: 0, length: string.length)
        for index in 0...occurrence {
            let found = string.range(of: substring, options: [], range: searchRange)
            guard found.location != NSNotFound else { return nil }
            if index == occurrence { return found.location }
            searchRange = NSRange(location: NSMaxRange(found), length: string.length - NSMaxRange(found))
        }
        return nil
    }

    /// 条件が成り立つまで、メインアクターを手放しながら待つ（上限 30 秒）
    static func waitUntil(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let clock = ContinuousClock()
        // CI のランナーではテストが並行して走り、待ち行列で待つ時間も含まれる。main でも 10 秒の待ちに余裕がなかった（2026-12-05）
        let deadline = clock.now + .seconds(30)
        while await !condition() {
            if clock.now > deadline {
                Issue.record("待っている条件が 30 秒たっても成り立たない", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// textStorage の変化を数える（文字の変化と、属性だけの変化を分ける）
    @MainActor final class EditCounter: NSObject {
        private(set) var characterEdits = 0
        /// 文字が変わらず、属性だけが変わった回数（ハイライトの塗り）
        private(set) var attributeEdits = 0
        private let textStorage: NSTextStorage

        init(_ textStorage: NSTextStorage) {
            self.textStorage = textStorage
            super.init()
            NotificationCenter.default.addObserver(
                self, selector: #selector(didProcessEditing(_:)),
                name: NSTextStorage.didProcessEditingNotification, object: textStorage
            )
        }

        @objc private func didProcessEditing(_ notification: Notification) {
            let mask = textStorage.editedMask
            if mask.contains(.editedCharacters) {
                characterEdits += 1
            } else if mask.contains(.editedAttributes) {
                attributeEdits += 1
            }
        }

        func reset() {
            characterEdits = 0
            attributeEdits = 0
        }

        isolated deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
}

/// 待ち合わせの門（テストで、パースやクエリを止めておく）
actor HighlightGate {
    private var isOpen = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func close() { isOpen = false }

    func open() {
        isOpen = true
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// 門を通る。閉じていれば開くまで待つ（キャンセルされても待つ）
    func pass() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    var waitingCount: Int { waiters.count }
}

/// 実際のハイライタの前に門を置き、呼ばれた回数を数える。
///
/// 門を通った後は、キャンセルされていても計算を続けて結果を返す（古い結果が戻ってくる状況を作るため）
struct GatedHighlighter: SyntaxHighlighting {
    let base = SyntaxHighlighter()
    let parseGate = HighlightGate()
    let reparseGate = HighlightGate()
    let highlightsGate = HighlightGate()

    @concurrent func parse(_ text: String, language: LanguageID) async throws -> SyntaxTree {
        await parseGate.pass()
        let base = base
        return try await Task.detached { try await base.parse(text, language: language) }.value
    }

    @concurrent func reparse(_ tree: SyntaxTree, edit: TextEdit, newText: String) async throws -> SyntaxTree {
        await reparseGate.pass()
        let base = base
        return try await Task.detached { try await base.reparse(tree, edit: edit, newText: newText) }.value
    }

    @concurrent func highlights(_ tree: SyntaxTree, in range: Range<Int>) async throws -> [HighlightRun] {
        await highlightsGate.pass()
        let base = base
        return try await Task.detached { try await base.highlights(tree, in: range) }.value
    }
}
