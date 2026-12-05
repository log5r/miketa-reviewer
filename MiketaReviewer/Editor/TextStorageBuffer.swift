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
/// 文字の変化は、文書に渡した後で `editObserver`（シンタックスハイライト。T17）と、`addEditObserver(_:)` で足した相手
/// （ガターの変更マーカー。T50）にも渡す。
final class TextStorageBuffer: NSObject, TextBuffer, NSTextStorageDelegate {
    /// 本文。エディタの NSLayoutManager がこれを表示する
    let textStorage: NSTextStorage
    /// 変化を知らせる文書
    private(set) weak var document: TextDocument?
    /// 最後に当てた本文の体裁（`CodeTextView` が使う。同じなら当て直さない）
    var appliedStyle: EditorTextStyle?
    /// 文字の変化を受け取る相手（シンタックスハイライト。設計書 8.1）。1 つだけで、弱く持つ
    weak var editObserver: (any TextStorageEditObserving)?
    /// ほかに文字の変化を受け取る相手（ガターの変更マーカー。T50）。弱く持つ
    private var additionalEditObservers: [WeakEditObserver] = []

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

    /// 文字の変化を受け取る相手を足す（`editObserver` の後に、足した順に呼ぶ）。弱く持つ
    func addEditObserver(_ observer: any TextStorageEditObserving) {
        additionalEditObservers.removeAll { $0.observer == nil || $0.observer === observer }
        additionalEditObservers.append(WeakEditObserver(observer: observer))
    }

    func removeEditObserver(_ observer: any TextStorageEditObserving) {
        additionalEditObservers.removeAll { $0.observer == nil || $0.observer === observer }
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
        for textView in textViews {
            textView.breakUndoCoalescing()
        }
    }

    /// 利用者の入力でない置き換え（T13 の読み直し、「ディスクの内容を読み込む」、そのアンドゥ・リドゥ）。
    /// この本文を表示しているテキストビューごとに、選択の範囲と、表示の上端にある文字とその行の上端からのずれを覚え、
    /// 置き換えた後に差の分だけずらして当て直す（設計書 8.1）。見ている位置より上で行が増減しても、見ている行が動かない
    func replaceCharactersKeepingView(in range: Range<Int>, with string: String) {
        let newLength = (string as NSString).length
        let anchors = textViews.map { EditorViewAnchor(capturing: $0) }
        textStorage.replaceCharacters(in: NSRange(range), with: string)
        for anchor in anchors {
            anchor.restore(replacing: range, withLength: newLength)
        }
    }

    /// この本文を表示しているテキストビュー
    private var textViews: [NSTextView] {
        textStorage.layoutManagers.flatMap { $0.textContainers.compactMap(\.textView) }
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
        for entry in additionalEditObservers {
            entry.observer?.textStorageDidEditCharacters(in: editedRange, changeInLength: delta)
        }
    }
}

/// 弱く持つ文字の変化の受け手
private struct WeakEditObserver {
    weak var observer: (any TextStorageEditObserving)?
}

/// テキストビューの選択と表示の位置を、本文の置き換えをまたいで保つ（T13。設計書 8.1）
@MainActor
struct EditorViewAnchor {
    let textView: NSTextView
    /// 選択の範囲（複数）
    let selections: [NSRange]
    /// 表示の上端にある文字。上端が本文の先頭なら nil（スクロールし直さない）
    let topCharacter: Int?
    /// 表示の上端の、その文字の行の上端からのずれ
    let topOffset: CGFloat

    init(capturing textView: NSTextView) {
        self.textView = textView
        selections = textView.selectedRanges.map(\.rangeValue)
        let visible = textView.visibleRect
        guard visible.minY > 0, let layoutManager = textView.layoutManager, let container = textView.textContainer,
              layoutManager.numberOfGlyphs > 0
        else {
            topCharacter = nil
            topOffset = 0
            return
        }
        let origin = textView.textContainerOrigin
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: visible.minY - origin.y), in: container)
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        topCharacter = layoutManager.characterIndexForGlyph(at: glyph)
        topOffset = visible.minY - (lineRect.minY + origin.y)
    }

    /// 置き換えの後に、覚えた選択と表示の位置を当て直す
    func restore(replacing range: Range<Int>, withLength newLength: Int) {
        let length = (textView.string as NSString).length
        let adjusted = selections.map { selection -> NSValue in
            let lower = min(Self.adjustedLocation(selection.location, replacing: range, withLength: newLength), length)
            let upper = min(max(Self.adjustedLocation(NSMaxRange(selection), replacing: range, withLength: newLength), lower), length)
            return NSValue(range: NSRange(location: lower, length: upper - lower))
        }
        textView.setSelectedRanges(adjusted, affinity: textView.selectionAffinity, stillSelecting: false)
        guard let topCharacter, let layoutManager = textView.layoutManager, layoutManager.numberOfGlyphs > 0 else { return }
        let character = min(Self.adjustedLocation(topCharacter, replacing: range, withLength: newLength), max(length - 1, 0))
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: character, length: 0))
        let glyph = min(layoutManager.glyphIndexForCharacter(at: character), layoutManager.numberOfGlyphs - 1)
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        textView.scroll(NSPoint(x: textView.visibleRect.minX, y: lineRect.minY + textView.textContainerOrigin.y + topOffset))
    }

    /// 置き換えの前の位置 `location` の、置き換えた後の位置（UTF-16）。範囲より前はそのまま、後ろは長さの増減の分ずらし、
    /// 範囲の中は置き換えた後の範囲に収める
    nonisolated static func adjustedLocation(_ location: Int, replacing range: Range<Int>, withLength newLength: Int) -> Int {
        if location <= range.lowerBound {
            return location
        }
        if location >= range.upperBound {
            return location + newLength - range.count
        }
        return min(location, range.lowerBound + newLength)
    }
}

/// textStorage の文字の変化を受け取る（設計書 8.1）。属性だけの変化では呼ばれない。
///
/// NSTextStorage の `processEditing` の中で呼ばれるので、受け手は記録と作業の予約だけを行い、textStorage に触れない。
protocol TextStorageEditObserving: AnyObject {
    /// `editedRange` は置き換えた後の範囲、`delta` は長さの増減（NSTextStorage の値をそのまま）
    func textStorageDidEditCharacters(in editedRange: NSRange, changeInLength delta: Int)
}
