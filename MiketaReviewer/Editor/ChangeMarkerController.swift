import AppKit
import DiffCore
import os
import WorkspaceKit

/// ガターの変更マーカー（T50。仕様 ED-07。設計書 8.1 の「ガターの変更マーカー」）の計算と「元に戻す」。
///
/// - 相手は HEAD（作業ツリーの形）、新側はエディタのバッファ（未保存の編集を含む。計画 2 の K9）。
///   相手は `ChangeMarkerBaseProviding`（`RepositoryModel`）が状態から決め、決まらない（制限モード、リポジトリでない、
///   読み込み前、未追跡、無視）なら印を出さず、git も実行しない
/// - 相手（コミットとパス）が変わったら読み直す。同じ相手なら読み直さない
/// - 文字の変化（`TextStorageBuffer` の受け手）ごとに、待ち時間の後で比べ直す。待っている間と比べている間に
///   変化があれば、その作業をキャンセルしてやり直す（まとめる）。結果は、写しを取った版が今の版と同じときだけ当てる
/// - IME の変換中は比べない。変換が終わったら（`markedTextDidEnd()`）比べ直す
/// - 閾値（ED-15 の暫定値）を超える文書と相手では印を出さない
@MainActor
final class ChangeMarkerController: TextStorageEditObserving {
    typealias Comparing = @Sendable (ChangeMarkerBaseText, String) async throws -> ChangeMarkerComparison
    typealias Sleep = @Sendable (Duration) async throws -> Void

    /// 入力が止まってから比べ直すまでの待ち（暫定。設計書 11 章）
    static let defaultDelay = Duration.milliseconds(300)

    private let document: TextDocument
    private let buffer: TextStorageBuffer
    private weak var textView: CodeTextView?
    private let provider: any ChangeMarkerBaseProviding
    private let path: @MainActor () -> WorkspacePath
    private let delay: Duration
    private let sleep: Sleep
    private let compare: Comparing

    /// いまの相手。印を出さないときは nil
    private(set) var base: ChangeMarkerBase?
    /// 読んで復号した相手
    private var baseText: ChangeMarkerBaseText?
    /// 最後に当てた比較
    private(set) var comparison: ChangeMarkerComparison?
    /// `comparison` の写しを取ったときの本文の版
    private var comparedRevision: UInt64?
    /// `comparison` を比べた相手の世代
    private var comparedGeneration: UInt64?
    /// 印が変わった（ガターを描き直す）
    var onChange: (@MainActor () -> Void)?

    private var observationTask: Task<Void, Never>?
    private var baseTask: Task<Void, Never>?
    private var comparisonTask: Task<Void, Never>?
    /// 相手の世代。相手が変わったら進め、古い相手の結果を捨てる
    private var baseGeneration: UInt64 = 0
    /// 作業の番号。キャンセルした作業が戻っても状態に触れないよう照合する
    private var comparisonToken: UInt64 = 0
    private var isWaitingForMarkedText = false
    private(set) var isStopped = false

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "Editor.changeMarkers")

    init(
        document: TextDocument,
        textView: CodeTextView,
        provider: any ChangeMarkerBaseProviding,
        path: @escaping @MainActor () -> WorkspacePath,
        delay: Duration = ChangeMarkerController.defaultDelay,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        compare: @escaping Comparing = { base, text in try await ChangeMarkerComparison.compare(base: base, current: text) }
    ) {
        guard let buffer = document.buffer as? TextStorageBuffer else {
            preconditionFailure("ChangeMarkerController は TextStorageBuffer の文書だけを扱う")
        }
        self.document = document
        self.buffer = buffer
        self.textView = textView
        self.provider = provider
        self.path = path
        self.delay = delay
        self.sleep = sleep
        self.compare = compare
        buffer.addEditObserver(self)
        textView.changeMarkerController = self
        observeBase()
    }

    isolated deinit {
        observationTask?.cancel()
        baseTask?.cancel()
        comparisonTask?.cancel()
    }

    /// 印（新側の行の順）。本文が変わった後、比べ直すまでは前の印のまま
    var markers: [ChangeMarker] {
        comparison?.markers ?? []
    }

    /// 印が今の本文と相手に合っているか（「元に戻す」はこのときだけできる）。相手が変わった直後は、
    /// 読み直して比べ終えるまで前の相手の印を描くが、合っていない扱いにする（古い HEAD の行で戻さない）
    var isUpToDate: Bool {
        comparison != nil && comparedRevision == document.contentRevision && comparedGeneration == baseGeneration
    }

    /// 行 `line` の印（ガターのクリック、メニューの「変更を表示」）
    func marker(atLine line: Int) -> ChangeMarker? {
        ChangeMarkers.marker(atLine: line, in: markers)
    }

    // MARK: - 寿命

    /// 作業を止め、以後は何もしない（タブを閉じたとき）。印を消す
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        observationTask?.cancel()
        baseTask?.cancel()
        comparisonTask?.cancel()
        observationTask = nil
        baseTask = nil
        comparisonTask = nil
        buffer.removeEditObserver(self)
        if textView?.changeMarkerController === self { textView?.changeMarkerController = nil }
        setComparison(nil, revision: nil)
    }

    /// 作業（相手の読み込みと比較）が終わるまで待つ（テスト用）。IME の変換を待っているときは戻る
    func waitUntilIdle() async {
        while let task = baseTask ?? comparisonTask {
            await task.value
        }
    }

    // MARK: - 相手

    private func observeBase() {
        let provider = provider
        let path = path
        let observations = Observations { provider.changeMarkerBase(for: path()) }
        observationTask = Task { [weak self] in
            for await base in observations {
                guard let self, !Task.isCancelled else { return }
                self.baseDidChange(base)
            }
        }
    }

    /// 相手が決まった・変わった（購読から。テストからも呼ぶ）。同じ相手なら何もしない
    func baseDidChange(_ newBase: ChangeMarkerBase?) {
        guard !isStopped else { return }
        let isFirst = baseGeneration == 0
        guard isFirst || newBase != base else { return }
        base = newBase
        baseGeneration += 1
        baseText = nil
        baseTask?.cancel()
        baseTask = nil
        comparisonTask?.cancel()
        comparisonTask = nil
        guard let newBase else {
            setComparison(nil, revision: nil)
            return
        }
        let generation = baseGeneration
        let provider = provider
        baseTask = Task { [weak self] in
            let text: ChangeMarkerBaseText?
            do {
                let data = try await provider.readChangeMarkerBase(newBase)
                text = try await ChangeMarkerBaseText.decode(data)
            } catch is CancellationError {
                self?.baseTaskDidEnd(generation)
                return
            } catch {
                Self.logger.error("変更マーカーの相手を読めなかった: \(String(describing: error), privacy: .public)")
                text = nil
            }
            guard let self, generation == self.baseGeneration, !Task.isCancelled else { return }
            self.baseTask = nil
            self.baseText = text
            if text == nil {
                // バイナリ、閾値を超える、読めない相手には印を出さない
                self.setComparison(nil, revision: nil)
            } else {
                self.scheduleComparison(after: nil)
            }
        }
    }

    private func baseTaskDidEnd(_ generation: UInt64) {
        if generation == baseGeneration { baseTask = nil }
    }

    // MARK: - 比較

    /// 文字の変化（`TextStorageBuffer` から。`processEditing` の中なので予約だけ）
    func textStorageDidEditCharacters(in editedRange: NSRange, changeInLength delta: Int) {
        scheduleComparison(after: delay)
    }

    /// IME の変換が終わった。待っていた比較を始める
    func markedTextDidEnd() {
        guard isWaitingForMarkedText else { return }
        isWaitingForMarkedText = false
        scheduleComparison(after: nil)
    }

    /// 比べ直しを予約する。前の予約と実行中の比較はキャンセルする
    private func scheduleComparison(after wait: Duration?) {
        guard !isStopped, baseText != nil else { return }
        comparisonTask?.cancel()
        comparisonToken += 1
        let token = comparisonToken
        let sleep = sleep
        comparisonTask = Task { [weak self] in
            if let wait, wait > .zero {
                do { try await sleep(wait) } catch { return }
            }
            await self?.compareNow(token: token)
        }
    }

    private func compareNow(token: UInt64) async {
        defer {
            if token == comparisonToken { comparisonTask = nil }
        }
        guard token == comparisonToken, !Task.isCancelled, let baseText else { return }
        if textView?.hasMarkedText() ?? false {
            isWaitingForMarkedText = true
            return
        }
        let lineIndex = document.lineIndex
        guard !ChangeMarkerComparison.exceedsLimits(utf16Length: lineIndex.utf16Length, lineCount: lineIndex.lineCount) else {
            setComparison(nil, revision: nil)
            return
        }
        let generation = baseGeneration
        let revision = document.contentRevision
        let text = buffer.string
        let result: ChangeMarkerComparison
        do {
            result = try await compare(baseText, text)
        } catch is CancellationError {
            return
        } catch {
            Self.logger.error("変更マーカーの比較に失敗した: \(String(describing: error), privacy: .public)")
            return
        }
        // 待っている間に本文か相手が変わったら当てない（編集は比較をキャンセルして予約し直す）
        guard token == comparisonToken, generation == baseGeneration, revision == document.contentRevision,
              !Task.isCancelled, !isStopped
        else { return }
        setComparison(result, revision: revision)
    }

    private func setComparison(_ comparison: ChangeMarkerComparison?, revision: UInt64?) {
        let oldMarkers = markers
        self.comparison = comparison
        comparedRevision = revision
        comparedGeneration = comparison == nil ? nil : baseGeneration
        if oldMarkers != markers || comparison == nil {
            onChange?()
        }
    }

    // MARK: - 元に戻す

    /// 印の変更を HEAD の行に戻す（仕様 ED-07）。バッファへのアンドゥできる編集で、保存はしない（K9）。
    /// 印が今の本文と合っていないとき、編集できないときは何もせず false
    @discardableResult
    func revert(_ marker: ChangeMarker) -> Bool {
        guard !isStopped, isUpToDate, let comparison, let textView, textView.isEditable,
              comparison.markers.contains(marker)
        else { return false }
        let edit = comparison.revertEdit(forChange: marker.change, lineIndex: document.lineIndex)
        let range = NSRange(edit.range)
        // ほかの入力と 1 つのアンドゥにまとめない
        textView.breakUndoCoalescing()
        guard textView.shouldChangeText(in: range, replacementString: edit.replacement),
              let textStorage = textView.textStorage
        else { return false }
        textStorage.replaceCharacters(in: range, with: NSAttributedString(string: edit.replacement, attributes: textView.typingAttributes))
        textView.didChangeText()
        textView.undoManager?.setActionName(ChangeMarkerPresentation.revertActionName)
        textView.breakUndoCoalescing()
        textView.setSelectedRange(NSRange(location: range.location, length: 0))
        // 待たずに比べ直す
        scheduleComparison(after: nil)
        return true
    }
}
