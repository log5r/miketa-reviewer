import AppKit
import DiffCore

/// エディタのレビューコメントのポップオーバーの中身（T72。設計書 2.5 の「エディタのコメント」。仕様 RV-02。計画 3 の M13）。
///
/// 差分のコメントの行と同じ部品（`DiffCommentCellView`）を縦に並べる。書き始めたばかりのコメント（識別子 0）は、
/// 取りやめるか保存するとポップオーバーを閉じる。下書きを足す、直す、消すのは受け手（エディタの画面）に任せる
final class EditorCommentPopoverController: NSViewController {
    static let accessibilityIdentifierValue = "editor-comment-popover"
    static let width: CGFloat = 400
    /// これより高くなったらスクロールする
    static let maximumHeight: CGFloat = 420

    /// 出しているコメント（作った順。書き始めたばかりのものは識別子 0）
    private(set) var items: [DiffCommentItem]
    /// 書いている状態のコメントの入力（識別子ごと）
    private(set) var drafts: [Int: String]
    /// 「コメント」。本文を受け手に渡す。足せた・直せたら true
    var onSave: (@MainActor (DiffCommentItem, String) -> Bool)?
    /// 「削除…」。受け手が確かめてから消す
    var onDelete: (@MainActor (Int) -> Void)?
    /// 閉じてほしい（書き始めたばかりのコメントを保存した、取りやめた）
    var onClose: (@MainActor () -> Void)?

    private let scrollView = NSScrollView()
    private let stack = FlippedView()
    private(set) var cells: [Int: DiffCommentCellView] = [:]

    init(items: [DiffCommentItem], drafts: [Int: String] = [:]) {
        self.items = items
        self.drafts = drafts
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        scrollView.documentView = stack
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.frame = NSRect(x: 0, y: 0, width: Self.width, height: 100)
        scrollView.setAccessibilityIdentifier(Self.accessibilityIdentifierValue)
        view = scrollView
        reload()
    }

    /// コメントを置き換える（下書きが変わったとき）。消えたコメントの入力は捨てる
    func setItems(_ newItems: [DiffCommentItem]) {
        let ids = Set(newItems.map(\.id))
        drafts = drafts.filter { ids.contains($0.key) }
        items = newItems
        reload()
    }

    /// 並べ直して大きさを決める
    func reload() {
        guard isViewLoaded else { return }
        var y: CGFloat = 4
        var used: Set<Int> = []
        for item in items {
            let cell = cells[item.id] ?? makeCell(id: item.id)
            used.insert(item.id)
            cell.configure(
                title: DiffCommentPresentation.title(side: item.side, lines: item.lines),
                body: item.body,
                editingText: drafts[item.id]
            )
            let height = DiffCommentCellView.height(body: item.body, editing: drafts[item.id] != nil, width: Self.width)
            cell.frame = NSRect(x: 0, y: y, width: Self.width, height: height)
            y += height
        }
        for (id, cell) in cells where !used.contains(id) {
            cell.removeFromSuperview()
            cells[id] = nil
        }
        let height = y + 4
        stack.frame = NSRect(x: 0, y: 0, width: Self.width, height: height)
        preferredContentSize = NSSize(width: Self.width, height: min(height, Self.maximumHeight))
    }

    private func makeCell(id: Int) -> DiffCommentCellView {
        let cell = DiffCommentCellView(frame: .zero)
        cell.editHandler = { [weak self] in self?.edit(id) }
        cell.deleteHandler = { [weak self] in self?.onDelete?(id) }
        cell.cancelHandler = { [weak self] in self?.cancel(id) }
        cell.saveHandler = { [weak self] in self?.save(id) }
        cell.textChangeHandler = { [weak self] text in
            guard let self, self.drafts[id] != nil else { return }
            self.drafts[id] = text
        }
        stack.addSubview(cell)
        cells[id] = cell
        return cell
    }

    /// 書いている状態のコメントの入力欄にフォーカスを移す
    func focus(_ id: Int) {
        guard let cell = cells[id], drafts[id] != nil else { return }
        view.window?.makeFirstResponder(cell.textView)
    }

    /// 最初の書いている状態のコメントにフォーカスを移す（ポップオーバーを出した後）
    func focusFirstEditor() {
        if let id = items.first(where: { drafts[$0.id] != nil })?.id {
            focus(id)
        }
    }

    func edit(_ id: Int) {
        guard let item = items.first(where: { $0.id == id }), drafts[id] == nil else { return }
        drafts[id] = item.body
        reload()
        focus(id)
    }

    func cancel(_ id: Int) {
        guard drafts[id] != nil else { return }
        if id == DiffCommentItem.composerID {
            onClose?()
            return
        }
        drafts[id] = nil
        reload()
    }

    /// 新しいコメントは空白だけなら足さない。直したコメントは空白だけなら元に戻す
    func save(_ id: Int) {
        guard let item = items.first(where: { $0.id == id }), let text = drafts[id] else { return }
        let isBlank = DiffCommentPresentation.isBlank(text)
        if id == DiffCommentItem.composerID {
            guard !isBlank, onSave?(item, text) == true else {
                NSSound.beep()
                return
            }
            drafts[id] = nil
            onClose?()
            return
        }
        if !isBlank {
            guard onSave?(item, text) == true else {
                NSSound.beep()
                return
            }
        }
        drafts[id] = nil
        reload()
    }
}

/// 上から並べるための、上下を反転したビュー
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
