import AppKit
import os
import SyntaxKit
import WorkspaceKit

/// 1 つのエディタに表示した文書のシンタックスハイライト（設計書 8.1 の「シンタックスハイライトの適用」。
/// 仕様 ED-02、NFR-04、NFR-09）。
///
/// - 持ち主は `DocumentViewController`。文書を `attach` したときに作り、タブを閉じたら `stop()` で止める。
///   木と未塗りの範囲はここに、色は文書の textStorage に残るので、タブを切り替えても保たれる
/// - パースとクエリは `SyntaxHighlighting` の `@concurrent` の関数でメインアクターの外で行い、メインアクターでは
///   本文の写しを取ることと、結果を textStorage の前景色に写すことだけを行う
/// - 文字の変化は `TextStorageBuffer` から受け、版を進めて `TextEdit` をまとめる。パースの結果は、写しを取った
///   版の木として受け入れ、その後の編集でもう一度増分パースする。塗る直前に版を確かめ、古い結果は塗らない
/// - 表示範囲を先に塗り、残りは `HighlightSchedule.maximumPaintLength` ずつ分けて塗る
/// - IME の変換中は textStorage の属性を変えない
final class SyntaxHighlightController: TextStorageEditObserving {
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "Editor.highlight")

    /// 作業の段階
    enum Phase: Equatable {
        case idle
        /// パースか増分パースを待っている。編集が来てもキャンセルしない（結果を受け入れて、続きを増分パースする）
        case parsing
        /// 範囲のクエリを待っている。編集が来たらキャンセルして、パースからやり直す
        case painting
    }

    private weak var textView: CodeTextView?
    private let buffer: TextStorageBuffer
    private let document: TextDocument
    private let highlighter: any SyntaxHighlighting
    let theme: SyntaxTheme
    /// 1 回に塗る長さの上限（UTF-16 単位）
    var maximumPaintLength = HighlightSchedule.maximumPaintLength

    /// 塗る言語。nil なら塗らない
    private(set) var language: LanguageID?
    /// 最後に受け入れた木。`isTreeCurrent` が偽なら、今の本文より古い
    private(set) var tree: SyntaxTree?
    /// 木が今の本文と一致するか
    var isTreeCurrent: Bool { tree != nil && treeVersion == version }
    /// まだ塗っていない範囲（今の本文の位置）
    private(set) var unpainted = IndexSet()
    private(set) var phase = Phase.idle
    /// IME の変換が終わるのを待っている
    private(set) var isWaitingForMarkedText = false
    /// 止めた（タブを閉じた）
    private(set) var isStopped = false

    /// 本文の版。文字が変わるたびに進む
    private(set) var version: UInt64 = 0
    /// `tree` をパースした写しの版
    private var treeVersion: UInt64 = 0
    /// `tree` より後の編集をまとめたもの
    private var pendingEdit: TextEdit?
    /// パースを待っている間の編集をまとめたもの（結果を受け入れたら `pendingEdit` になる）
    private var editsDuringParse: TextEdit?
    /// 前景色を塗ったことがあるか（言語が nil に変わったとき、本文の色に戻すかどうか）
    private var hasPainted = false
    /// 文法を読み込めなかった言語。同じ言語では再び試さない
    private var unavailableLanguage: LanguageID?

    private var work: Task<Void, Never>?
    /// 今の作業の番号。キャンセルした作業が戻ってきても状態に触れないよう照合する
    private var workToken: UInt64 = 0

    /// 塗った範囲を知らせる（テスト用）
    var didPaint: ((Range<Int>) -> Void)?

    init(
        textView: CodeTextView,
        document: TextDocument,
        language: LanguageID?,
        highlighter: any SyntaxHighlighting = SyntaxHighlighter(),
        theme: SyntaxTheme = .standard
    ) {
        guard let buffer = document.buffer as? TextStorageBuffer else {
            preconditionFailure("SyntaxHighlightController は TextStorageBuffer の文書だけを塗る")
        }
        self.textView = textView
        self.buffer = buffer
        self.document = document
        self.highlighter = highlighter
        self.theme = theme
        buffer.editObserver = self
        textView.highlightController = self
        if let language {
            self.language = language
            unpainted = wholeDocument
            startWork()
        }
    }

    isolated deinit {
        work?.cancel()
    }

    private var wholeDocument: IndexSet {
        IndexSet(integersIn: 0..<buffer.length)
    }

    // MARK: - 要求

    /// 言語を決め直す（名前の変化。T14）。変わったときだけ、木を捨てて全体を塗り直す。nil なら色を外す
    func setLanguage(_ language: LanguageID?) {
        guard !isStopped, language != self.language else { return }
        self.language = language
        restart()
    }

    /// 木を捨てて、全体をパースし直して塗り直す（T13 の再読み込みの後、テーマの差し替え）
    func rehighlightAll() {
        guard !isStopped else { return }
        unavailableLanguage = nil
        restart()
    }

    /// 作業を止め、以後は何もしない（タブを閉じたとき）。塗った色は textStorage に残る
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        cancelWork()
        phase = .idle
        if buffer.editObserver === self { buffer.editObserver = nil }
        if textView?.highlightController === self { textView?.highlightController = nil }
    }

    /// 作業が終わるまで待つ（テスト用）。IME の変換を待っているときは戻る
    func waitUntilIdle() async {
        while let work {
            await work.value
        }
    }

    private func restart() {
        cancelWork()
        tree = nil
        pendingEdit = nil
        editsDuringParse = nil
        unpainted = language != nil || hasPainted ? wholeDocument : IndexSet()
        startWork()
    }

    // MARK: - 文字の変化（TextStorageEditObserving）

    /// NSTextStorage の `processEditing` の中で呼ばれる。記録と作業の予約だけを行い、textStorage に触れない
    func textStorageDidEditCharacters(in editedRange: NSRange, changeInLength delta: Int) {
        guard !isStopped else { return }
        version &+= 1
        let edit = TextEdit(editedRange: editedRange.location..<NSMaxRange(editedRange), changeInLength: delta)
        if tree != nil {
            pendingEdit = pendingEdit.map { $0.followed(by: edit) } ?? edit
        }
        if phase == .parsing {
            editsDuringParse = editsDuringParse.map { $0.followed(by: edit) } ?? edit
        }
        let repaint = language != nil || hasPainted
            ? HighlightSchedule.lineRange(containing: edit.newRange, in: document.lineIndex)
            : nil
        HighlightSchedule.apply(edit, to: &unpainted, repainting: repaint, length: buffer.length)
        guard language != nil || !unpainted.isEmpty else { return }
        if phase == .painting {
            // 古い版のクエリを待たずに、増分パースからやり直す
            cancelWork()
        }
        startWork()
    }

    // MARK: - 選択と IME

    /// 挿入位置が動いた。入力の色（typing attributes の前景色）を、挿入位置の直前の文字の色にする。
    ///
    /// プレーンテキストの NSTextView は入力の属性を直前の文字から引き継がないので、そのままでは入力した文字が
    /// 塗り直されるまで本文の色になる（設計書 8.1）
    func selectionDidChange() {
        guard !isStopped, let textView, let textStorage = textView.textStorage, !textView.hasMarkedText(),
              textView.selectedRanges.count == 1
        else { return }
        let selection = textView.selectedRange()
        guard selection.length == 0, selection.location <= textStorage.length else { return }
        let color = selection.location > 0
            ? textStorage.attribute(.foregroundColor, at: selection.location - 1, effectiveRange: nil) as? NSColor
            : nil
        let target = color ?? NSColor.textColor
        if (textView.typingAttributes[.foregroundColor] as? NSColor) !== target {
            var attributes = textView.typingAttributes
            attributes[.foregroundColor] = target
            textView.typingAttributes = attributes
        }
    }

    /// IME の変換が終わった（`unmarkText`）。保留した塗りを再開する
    func markedTextDidEnd() {
        guard !isStopped, isWaitingForMarkedText else { return }
        isWaitingForMarkedText = false
        startWork()
    }

    // MARK: - 作業

    private func startWork() {
        guard !isStopped, work == nil else { return }
        isWaitingForMarkedText = false
        workToken &+= 1
        let token = workToken
        work = Task { [weak self] in
            await self?.run(token: token)
        }
    }

    private func cancelWork() {
        work?.cancel()
        work = nil
        workToken &+= 1
        if phase == .parsing { editsDuringParse = nil }
        phase = .idle
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        token == workToken && !isStopped && !Task.isCancelled
    }

    private func run(token: UInt64) async {
        defer {
            if token == workToken {
                work = nil
                phase = .idle
            }
        }
        while isCurrent(token) {
            if let language, language != unavailableLanguage, !isTreeCurrent {
                guard await updateTree(language: language, token: token) else { return }
                continue
            }
            guard let range = nextRange() else { return }
            if textView?.hasMarkedText() ?? false {
                isWaitingForMarkedText = true
                return
            }
            phase = .painting
            let paintVersion = version
            let runs: [HighlightRun]
            if let tree, language != nil, language != unavailableLanguage {
                do {
                    runs = try await highlighter.highlights(tree, in: range)
                } catch {
                    if !(error is CancellationError) {
                        Self.logger.error("ハイライトのクエリに失敗した: \(String(describing: error), privacy: .public)")
                    }
                    return
                }
            } else {
                // 言語がない（色を外す）。メインアクターを続けて止めないよう、範囲ごとに手放す
                await Task.yield()
                runs = []
            }
            guard isCurrent(token) else { return }
            // 待っている間に本文が変わった（編集はクエリの作業をキャンセルするので、ふつうはここに来ない）
            guard version == paintVersion else { continue }
            if textView?.hasMarkedText() ?? false {
                isWaitingForMarkedText = true
                return
            }
            paint(runs, in: range)
        }
    }

    /// 本文の写しを取ってパースし、結果を写しの版の木として受け入れる。続けてよければ true
    private func updateTree(language: LanguageID, token: UInt64) async -> Bool {
        phase = .parsing
        editsDuringParse = nil
        let snapshotVersion = version
        let text = buffer.string
        let base = tree.flatMap { tree in pendingEdit.map { (tree: tree, edit: $0) } }
        let result: SyntaxTree
        do {
            if let base {
                result = try await highlighter.reparse(base.tree, edit: base.edit, newText: text)
            } else {
                result = try await highlighter.parse(text, language: language)
            }
        } catch is CancellationError {
            return false
        } catch {
            guard isCurrent(token) else { return false }
            if base != nil {
                // 増分パースが合わない（起きないはず）。木を捨てて全体をパースし直す
                Self.logger.error("増分パースに失敗した: \(String(describing: error), privacy: .public)")
                tree = nil
                pendingEdit = nil
                unpainted = wholeDocument
                return true
            }
            Self.logger.error("パースに失敗した（\(language.rawValue, privacy: .public)）: \(String(describing: error), privacy: .public)")
            unavailableLanguage = language
            if !hasPainted { unpainted = IndexSet() }
            return false
        }
        guard isCurrent(token), self.language == language else { return false }
        let editsAfter = editsDuringParse
        editsDuringParse = nil
        tree = result
        treeVersion = snapshotVersion
        pendingEdit = editsAfter
        for changed in result.changedRanges {
            let range = editsAfter.map { HighlightSchedule.map(changed, through: $0) } ?? changed
            unpainted.insert(integersIn: range)
        }
        HighlightSchedule.clamp(&unpainted, to: buffer.length)
        return true
    }

    private func nextRange() -> Range<Int>? {
        let visible = textView.map { Range($0.engine.visibleCharacterRange()) ?? 0..<0 } ?? 0..<0
        return HighlightSchedule.nextRange(
            unpainted: unpainted, visible: visible, lineIndex: document.lineIndex, maximumLength: maximumPaintLength
        )
    }

    private func paint(_ runs: [HighlightRun], in range: Range<Int>) {
        guard let textView else { return }
        textView.engine.applyHighlights(runs, in: NSRange(range), theme: theme)
        unpainted.remove(integersIn: range)
        hasPainted = true
        let caret = textView.selectedRange()
        if caret.length == 0, caret.location > range.lowerBound, caret.location <= range.upperBound {
            selectionDidChange()
        }
        didPaint?(range)
    }
}
