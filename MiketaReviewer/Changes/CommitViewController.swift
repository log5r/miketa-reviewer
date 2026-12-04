import AppKit
import GitKit
import WorkspaceKit
import os

/// コミットの入力欄の文言（T47。設計書 2.3 の「コミットの入力欄」。仕様 GIT-04、NFR-09）
nonisolated enum CommitPresentation {
    static var subjectPlaceholder: String {
        String(localized: "Summary", comment: "Placeholder of the commit subject field in the Changes navigator")
    }

    static var bodyPlaceholder: String {
        String(localized: "Description", comment: "Placeholder of the commit message body in the Changes navigator")
    }

    static var amend: String {
        String(localized: "Amend", comment: "Checkbox under the commit message that replaces the last commit")
    }

    static var signOff: String {
        String(localized: "Sign-off", comment: "Checkbox under the commit message that adds a Signed-off-by trailer")
    }

    static var commit: String {
        String(localized: "Commit", comment: "Button under the commit message in the Changes navigator")
    }

    static var commitAndPush: String {
        String(localized: "Commit and Push", comment: "Menu item of the Commit button that commits and then pushes")
    }

    static var cancel: String {
        String(localized: "Cancel", comment: "Button that closes an alert without doing anything")
    }

    /// コミットのボタンのヘルプタグ。コミットできなければその理由（⌘↩ は入力欄で効く）
    static func commitHelp(for blocker: CommitBlocker?) -> String {
        switch blocker {
        case nil:
            String(localized: "Commit the staged changes (⌘Return in the message)", comment: "Help tag of the Commit button when it can commit")
        case .unavailable?:
            String(localized: "The repository isn’t ready, or another Git operation is running.", comment: "Help tag of the Commit button while the repository isn't loaded or busy")
        case .emptySubject?:
            String(localized: "Enter a summary to commit.", comment: "Help tag of the Commit button when the summary is empty")
        case .nothingStaged?:
            String(localized: "Stage changes to commit.", comment: "Help tag of the Commit button when nothing is staged")
        case .unresolvedConflicts?:
            String(localized: "Resolve the conflicts and stage the files to commit.", comment: "Help tag of the Commit button when conflicts remain")
        }
    }

    /// 進捗の行の文字。操作の最中でなければ nil
    static func status(for activity: CommitComposer.Activity) -> String? {
        switch activity {
        case .idle:
            nil
        case .committing:
            String(localized: "Committing…", comment: "Shown under the commit message while committing")
        case .pushing(let progress?):
            if let phase = progress.phase, let fraction = progress.fraction {
                String(localized: "Pushing: \(phase) \(fraction.formatted(.percent.precision(.fractionLength(0))))", comment: "Shown under the commit message while pushing. The arguments are Git's progress phase and the percentage")
            } else {
                String(localized: "Pushing: \(progress.line)", comment: "Shown under the commit message while pushing. The argument is Git's progress line")
            }
        case .pushing(nil):
            String(localized: "Pushing…", comment: "Shown under the commit message while pushing")
        }
    }
}

/// コミットの入力欄の確認（テストで差し替える）
protocol CommitPrompting {
    /// プッシュ先のリモートを選ばせる（K11）。キャンセルなら nil
    func chooseRemote(_ remotes: [String], on window: NSWindow) async -> String?
}

/// リモートを選ぶシート（`NSAlert` にポップアップを付けたもの）
struct CommitAlert: CommitPrompting {
    func chooseRemote(_ remotes: [String], on window: NSWindow) async -> String? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Choose a remote to push to.", comment: "Title of the sheet that asks which remote to push a branch without upstream to")
        alert.informativeText = String(
            localized: "The branch has no upstream. It’ll be pushed to a branch with the same name on the remote you choose, and that branch becomes its upstream.",
            comment: "Explanation in the sheet that asks which remote to push to"
        )
        let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26), pullsDown: false)
        popUp.addItems(withTitles: remotes)
        popUp.setAccessibilityLabel(String(localized: "Remote", comment: "Accessibility label of the remote pop-up in the sheet that asks which remote to push to"))
        alert.accessoryView = popUp
        alert.addButton(withTitle: String(localized: "Push", comment: "Default button of the sheet that asks which remote to push to"))
        alert.addButton(withTitle: CommitPresentation.cancel)
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return nil }
        return popUp.titleOfSelectedItem
    }
}

/// コミットの入力欄をまとめたビュー。入力欄にフォーカスがあるときの ⌘↩ を受ける（GIT-04）
final class CommitPanelView: NSView {
    /// ⌘↩ を押したときに呼ぶ
    var onCommitKey: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard Self.isCommitKey(event), let textView = window?.firstResponder as? NSTextView, contains(textView) else {
            return super.performKeyEquivalent(with: event)
        }
        // 入力中の文字（IME の変換中）があれば、確定前の文字でコミットしない
        if !textView.hasMarkedText() {
            onCommitKey?()
        }
        return true
    }

    /// ⌘↩（テンキーの Enter を含む）。ほかの修飾キーがあれば違う
    static func isCommitKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]) == .command else {
            return false
        }
        return event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{3}"
    }

    /// 文字の入力（本文か、件名のフィールドエディタ）がこのビューの中にあるか
    private func contains(_ textView: NSTextView) -> Bool {
        if textView.isDescendant(of: self) { return true }
        return textView.isFieldEditor && (textView.delegate as? NSView)?.isDescendant(of: self) == true
    }
}

/// 本文の欄。空のときにプレースホルダを描き、Tab と ⇧Tab で前後の部品へ移る
final class CommitBodyTextView: NSTextView {
    var placeholder = "" {
        didSet {
            setAccessibilityPlaceholderValue(placeholder)
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        let origin = NSPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: textContainerOrigin.y)
        (placeholder as NSString).draw(at: origin, withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor,
        ])
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func insertTab(_ sender: Any?) {
        window?.selectNextKeyView(self)
    }

    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }
}

/// 「変更」ナビゲータの下部のコミットの入力欄（T47。設計書 2.3 の「コミットの入力欄」。仕様 GIT-04、GIT-06、GIT-08）。
///
/// 件名と本文、amend と sign-off、コミットのボタン（メニューに「コミットしてプッシュ」）を出し、`CommitComposer` に渡す
final class CommitViewController: NSViewController {
    /// UI テストで探すための識別子（NFR-09）
    enum Identifier {
        static let panel = "commit-panel"
        static let subject = "commit-subject"
        static let body = "commit-body"
        static let amend = "commit-amend"
        static let signOff = "commit-sign-off"
        static let commit = "commit-button"
        static let status = "commit-status"
        static let cancel = "commit-cancel"
    }

    let composer: CommitComposer
    let subjectField = NSTextField(string: "")
    let bodyTextView = CommitBodyTextView()
    let amendCheckbox = NSButton(checkboxWithTitle: CommitPresentation.amend, target: nil, action: nil)
    let signOffCheckbox = NSButton(checkboxWithTitle: CommitPresentation.signOff, target: nil, action: nil)
    private(set) var commitButton: NSComboButton!
    let statusLabel = NSTextField(labelWithString: "")
    let cancelButton = NSButton(title: CommitPresentation.cancel, target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private let bodyScrollView = NSScrollView()

    /// ナビゲータのほかの操作（ステージなど）が動いていないか。持ち主が設定する
    var canStartOperation: @MainActor () -> Bool = { true }
    private let prompter: any CommitPrompting
    private let logger = Logger(subsystem: AppLog.subsystem, category: "App.commit")
    private var observation: Task<Void, Never>?
    /// 実行中のコミット（としてプッシュ）。同時に 2 つ始めない
    private(set) var commitTask: Task<Void, Never>? {
        didSet { updateControls() }
    }

    init(composer: CommitComposer, prompter: any CommitPrompting = CommitAlert()) {
        self.composer = composer
        self.prompter = prompter
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        observation?.cancel()
        commitTask?.cancel()
    }

    // MARK: - ビュー

    override func loadView() {
        let panel = CommitPanelView()
        panel.onCommitKey = { [weak self] in self?.commitFromKeyboard() }
        panel.setAccessibilityIdentifier(Identifier.panel)

        let separator = NSBox()
        separator.boxType = .separator

        subjectField.placeholderString = CommitPresentation.subjectPlaceholder
        subjectField.setAccessibilityLabel(CommitPresentation.subjectPlaceholder)
        subjectField.setAccessibilityIdentifier(Identifier.subject)
        subjectField.lineBreakMode = .byTruncatingTail
        subjectField.cell?.isScrollable = true
        subjectField.cell?.wraps = false
        subjectField.delegate = self

        configureBody()

        amendCheckbox.target = self
        amendCheckbox.action = #selector(amendChanged(_:))
        amendCheckbox.setAccessibilityIdentifier(Identifier.amend)
        signOffCheckbox.target = self
        signOffCheckbox.action = #selector(signOffChanged(_:))
        signOffCheckbox.setAccessibilityIdentifier(Identifier.signOff)
        let options = NSStackView(views: [amendCheckbox, signOffCheckbox])
        options.orientation = .horizontal
        options.spacing = 12

        let menu = NSMenu()
        let pushItem = menu.addItem(withTitle: CommitPresentation.commitAndPush, action: #selector(commitAndPush(_:)), keyEquivalent: "")
        pushItem.target = self
        let button = NSComboButton(title: CommitPresentation.commit, menu: menu, target: self, action: #selector(commit(_:)))
        button.style = .split
        button.setAccessibilityIdentifier(Identifier.commit)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        commitButton = button

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setAccessibilityIdentifier(Identifier.status)
        cancelButton.controlSize = .small
        cancelButton.bezelStyle = .push
        cancelButton.target = self
        cancelButton.action = #selector(cancelPush(_:))
        cancelButton.setAccessibilityIdentifier(Identifier.cancel)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [progress, statusLabel, spacer, cancelButton, button])
        actions.orientation = .horizontal
        actions.spacing = 6
        actions.detachesHiddenViews = true

        let stack = NSStackView(views: [subjectField, bodyScrollView, options, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for view in [separator, stack] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            panel.addSubview(view)
        }
        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: panel.topAnchor),
            separator.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            stack.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10),
            stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -10),
            subjectField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bodyScrollView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bodyScrollView.heightAnchor.constraint(equalToConstant: 64),
            actions.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        view = panel
    }

    private func configureBody() {
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.borderType = .bezelBorder
        bodyScrollView.drawsBackground = true
        let textView = bodyTextView
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = .width
        textView.textContainer?.widthTracksTextView = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 2, height: 3)
        // コミットのメッセージは文字どおりに残す（Xcode のコミットの欄と同じ）
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.placeholder = CommitPresentation.bodyPlaceholder
        textView.setAccessibilityLabel(CommitPresentation.bodyPlaceholder)
        textView.setAccessibilityIdentifier(Identifier.body)
        textView.delegate = self
        bodyScrollView.documentView = textView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        syncFromComposer()
        observeComposer()
    }

    /// モデルの変化（amend やマージのメッセージ、コミットの後の空の欄、進捗、コミットの可否）を欄に写す
    private func observeComposer() {
        let composer = composer
        observation = Task { [weak self] in
            for await _ in Observations({ (composer.subject, composer.body, composer.amend, composer.signOff, composer.activity, composer.blocker, composer.canAmend) }) {
                guard let self else { return }
                self.syncFromComposer()
            }
        }
    }

    private func syncFromComposer() {
        if subjectField.stringValue != composer.subject {
            subjectField.stringValue = composer.subject
        }
        if bodyTextView.string != composer.body {
            bodyTextView.string = composer.body
            bodyTextView.needsDisplay = true
        }
        updateControls()
    }

    /// ボタン、チェックボックス、進捗の表示を、モデルとナビゲータの状態に合わせる
    func updateControls() {
        guard isViewLoaded else { return }
        let idle = composer.activity == .idle && commitTask == nil
        subjectField.isEnabled = idle
        bodyTextView.isEditable = idle
        amendCheckbox.state = composer.amend ? .on : .off
        amendCheckbox.isEnabled = idle && (composer.canAmend || composer.amend)
        signOffCheckbox.state = composer.signOff ? .on : .off
        signOffCheckbox.isEnabled = idle
        commitButton.isEnabled = canCommit
        commitButton.toolTip = CommitPresentation.commitHelp(for: canStartOperation() ? composer.blocker : .unavailable)

        let status = CommitPresentation.status(for: composer.activity)
        statusLabel.stringValue = status ?? ""
        statusLabel.isHidden = status == nil
        statusLabel.setAccessibilityValue(status)
        if status == nil {
            progress.stopAnimation(nil)
        } else {
            progress.startAnimation(nil)
        }
        if case .pushing = composer.activity {
            cancelButton.isHidden = false
        } else {
            cancelButton.isHidden = true
        }
    }

    /// コミットを始められるか
    var canCommit: Bool {
        composer.blocker == nil && commitTask == nil && canStartOperation()
    }

    /// 件名の欄にフォーカスを移す（ソース管理 > コミット…）
    func focusSubject() {
        view.window?.makeFirstResponder(subjectField)
    }

    // MARK: - 操作

    @objc private func amendChanged(_ sender: NSButton) {
        let amend = sender.state == .on
        let composer = composer
        Task { [weak self] in
            do {
                try await composer.setAmend(amend)
            } catch {
                self?.report(error)
            }
            self?.syncFromComposer()
        }
    }

    @objc private func signOffChanged(_ sender: NSButton) {
        composer.signOff = sender.state == .on
    }

    @objc func commit(_ sender: Any?) {
        startCommit(push: false)
    }

    @objc func commitAndPush(_ sender: Any?) {
        startCommit(push: true)
    }

    /// ⌘↩。コミットできなければビープ
    private func commitFromKeyboard() {
        guard canCommit else {
            NSSound.beep()
            return
        }
        startCommit(push: false)
    }

    /// プッシュを止める（コミットは残る）
    @objc func cancelPush(_ sender: Any?) {
        guard case .pushing = composer.activity else { return }
        commitTask?.cancel()
    }

    func startCommit(push: Bool) {
        guard canCommit, let window = view.window else { return }
        let composer = composer
        let prompter = prompter
        commitTask = Task { [weak self] in
            do {
                _ = try await composer.commit(push: push) { remotes in await prompter.chooseRemote(remotes, on: window) }
            } catch {
                self?.logger.error("Committing failed: \(String(describing: error), privacy: .private)")
                if let content = ErrorPresenter.content(forCommit: error) {
                    ErrorPresenter().present(content, for: window)
                }
            }
            self?.commitTask = nil
        }
    }

    private func report(_ error: any Error) {
        logger.error("A commit option failed: \(String(describing: error), privacy: .private)")
        ErrorPresenter().present(error, for: view.window)
    }
}

extension CommitViewController: NSTextFieldDelegate, NSTextViewDelegate {
    func controlTextDidChange(_ notification: Notification) {
        composer.subject = subjectField.stringValue
    }

    /// 件名の欄の Return は本文の欄へ移る（コミットは ⌘↩ だけ）
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        view.window?.makeFirstResponder(bodyTextView)
        return true
    }

    func textDidChange(_ notification: Notification) {
        composer.body = bodyTextView.string
    }
}

extension CommitViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(commitAndPush(_:)), #selector(commit(_:)):
            canCommit
        default:
            true
        }
    }
}
