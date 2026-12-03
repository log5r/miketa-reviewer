import AppKit
import WorkspaceKit

/// `TextBuffer` の textStorage による実装（設計書 8.1）。
///
/// 文字が変わるたびに、NSTextStorage の `editedRange` と `changeInLength` をそのまま
/// `TextDocument.bufferDidChange(editedRange:changeInLength:)` に渡す。属性だけの変化（ハイライト、フォント）
/// では呼ばない。文書がバッファを強く持つので、バッファは文書を弱く持つ。
///
/// 1 つの文書に 1 つ作り、タブを切り替えても textStorage ごと保つ（T11）。`CodeTextView.attach(_:)` で
/// エディタに載せる。
///
/// 文字の変化は、文書に渡した後で `editObserver`（シンタックスハイライト。T17）にも渡す。
final class TextStorageBuffer: NSObject, TextBuffer, NSTextStorageDelegate {
    /// 本文。エディタの NSLayoutManager がこれを表示する
    let textStorage: NSTextStorage
    /// 変化を知らせる文書
    private(set) weak var document: TextDocument?
    /// 最後に当てた本文の体裁（`CodeTextView` が使う。同じなら当て直さない）
    var appliedStyle: EditorTextStyle?
    /// 文字の変化を受け取る相手（シンタックスハイライト。設計書 8.1）。1 つだけで、弱く持つ
    weak var editObserver: (any TextStorageEditObserving)?

    init(text: String) {
        textStorage = NSTextStorage(string: text)
        super.init()
        textStorage.delegate = self
    }

    /// 復号したテキストからバッファと文書を作り、互いを結び付ける（ファイルを開く流れ。設計書 8.1）。
    static func makeDocument(decoded: DecodedText, diskFingerprint: DiskFingerprint) -> TextDocument {
        let buffer = TextStorageBuffer(text: decoded.text)
        let document = TextDocument(decoded: decoded, diskFingerprint: diskFingerprint, buffer: buffer)
        buffer.document = document
        return document
    }

    // MARK: - TextBuffer

    var length: Int {
        textStorage.length
    }

    var string: String {
        textStorage.string
    }

    func substring(in range: Range<Int>) -> String {
        // `textStorage.string` は全体を写すので、範囲だけを取り出せる mutableString を使う
        textStorage.mutableString.substring(with: NSRange(range))
    }

    func replaceCharacters(in range: Range<Int>, with string: String) {
        textStorage.replaceCharacters(in: NSRange(range), with: string)
    }

    /// 保存の写しの直前に、この本文を表示しているエディタの入力のまとめを切る（設計書 8.1。T12）。
    /// 切らないと、保存の後に打った文字が保存の前のアンドゥの単位に入り、未保存として数えられない
    func breakUndoCoalescing() {
        for layoutManager in textStorage.layoutManagers {
            for container in layoutManager.textContainers {
                container.textView?.breakUndoCoalescing()
            }
        }
    }

    // MARK: - NSTextStorageDelegate

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        document?.bufferDidChange(
            editedRange: editedRange.location..<NSMaxRange(editedRange),
            changeInLength: delta
        )
        editObserver?.textStorageDidEditCharacters(in: editedRange, changeInLength: delta)
    }
}

/// textStorage の文字の変化を受け取る（設計書 8.1）。属性だけの変化では呼ばれない。
///
/// NSTextStorage の `processEditing` の中で呼ばれるので、受け手は記録と作業の予約だけを行い、textStorage に触れない。
protocol TextStorageEditObserving: AnyObject {
    /// `editedRange` は置き換えた後の範囲、`delta` は長さの増減（NSTextStorage の値をそのまま）
    func textStorageDidEditCharacters(in editedRange: NSRange, changeInLength delta: Int)
}
