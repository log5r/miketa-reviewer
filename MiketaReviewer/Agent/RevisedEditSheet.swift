import AgentKit
import AppKit
import WorkspaceKit

/// 「編集して承認…」のシート（T68。AG-07、計画 3 の M10。設計書 2.5 の「編集の提案のタブ」）。
///
/// 提案の直せる文字列（Write は全文、Edit は置換の後の文字列）を等幅の `NSTextView` で直させる。Return は改行なので、
/// 承認は ⌘Return（既定のボタンの体裁は付けない）、取りやめは ⎋
final class RevisedEditSheet: NSViewController {
    static let textViewAccessibilityIdentifier = "agent-revise-edit-text"
    static let approveButtonAccessibilityIdentifier = "agent-revise-edit-approve"

    let proposal: EditProposal
    let textView: NSTextView
    private let scrollView: NSScrollView
    /// 閉じたときに呼ぶ。直した文字列、取りやめなら nil
    var onFinish: (@MainActor (String?) -> Void)?

    init(proposal: EditProposal) {
        self.proposal = proposal
        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as! NSTextView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let title = NSTextField(labelWithString: AgentStrings.reviseTitle)
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let isWholeFile = if case .write = proposal.edit { true } else { false }
        let message = NSTextField(wrappingLabelWithString: AgentStrings.reviseMessage(name: proposal.path.name, isWholeFile: isWholeFile))
        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.string = proposal.revisableText
        textView.setAccessibilityLabel(AgentStrings.reviseTitle)
        textView.setAccessibilityIdentifier(Self.textViewAccessibilityIdentifier)
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true

        let cancel = NSButton(title: AgentStrings.cancel, target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let approve = NSButton(title: AgentStrings.approve, target: self, action: #selector(approve(_:)))
        approve.keyEquivalent = "\r"
        approve.keyEquivalentModifierMask = .command
        approve.setAccessibilityIdentifier(Self.approveButtonAccessibilityIdentifier)
        let buttons = NSStackView()
        buttons.addView(cancel, in: .trailing)
        buttons.addView(approve, in: .trailing)

        let stack = NSStackView(views: [title, message, scrollView, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for view in [message, scrollView, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true
        }
        scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        stack.setFrameSize(NSSize(width: 600, height: 420))
        view = stack
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(textView)
    }

    @objc func approve(_ sender: Any?) {
        finish(textView.string)
    }

    @objc func cancel(_ sender: Any?) {
        finish(nil)
    }

    /// 結果を返してからシートを閉じる。`endSheet` は `beginSheet` の終わりの処理（ボタン以外で閉じたときの取りやめ）を
    /// その場で呼ぶので、先に閉じると書いた内容より先に取りやめが返る
    private func finish(_ result: String?) {
        let onFinish = onFinish
        self.onFinish = nil
        onFinish?(result)
        if let sheet = view.window {
            sheet.sheetParent?.endSheet(sheet)
        }
    }

    /// ウィンドウのシートで尋ねる。ウィンドウがなければ取りやめ（nil）
    static func run(for proposal: EditProposal, in window: NSWindow?) async -> String? {
        guard let window else { return nil }
        let controller = RevisedEditSheet(proposal: proposal)
        let sheet = NSWindow(contentViewController: controller)
        sheet.styleMask = [.titled, .resizable]
        sheet.setContentSize(NSSize(width: 600, height: 420))
        sheet.contentMinSize = NSSize(width: 420, height: 300)
        return await withCheckedContinuation { continuation in
            controller.onFinish = { continuation.resume(returning: $0) }
            // ボタン以外で閉じられた（ウィンドウを閉じた）ら取りやめにする。ボタンで閉じたときは呼び終えている
            window.beginSheet(sheet) { _ in
                controller.onFinish?(nil)
                controller.onFinish = nil
            }
        }
    }
}
