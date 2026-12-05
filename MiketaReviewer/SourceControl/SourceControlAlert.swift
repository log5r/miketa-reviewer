import AppKit
import GitKit
import WorkspaceKit

/// ブランチとリモート操作のシート（T48。テストで差し替える）
@MainActor
protocol SourceControlPrompting: Sendable {
    /// プッシュ先のリモートを選ばせる（K11）。キャンセルなら nil
    func chooseRemote(_ remotes: [String], on window: NSWindow) async -> String?
    /// 強制プッシュしてよいかを確かめる（GIT-06。設定によらず必ず出す）
    func confirmForcePush(_ request: PushRequest, on window: NSWindow) async -> Bool
    /// プッシュの拒否を知らせる。「強制プッシュ…」を選んだら true
    func offerForcePush(_ request: PushRequest, error: any Error, on window: NSWindow) async -> Bool
    /// 新しいブランチの名前を尋ねる。`validate` が nil を返す名前だけを受け付ける。キャンセルなら nil
    func newBranchName(hint: String, on window: NSWindow, validate: @escaping @MainActor (String) async -> String?) async -> String?
    /// 知らせる（pull が競合で止まったときなど）
    func inform(message: String, informativeText: String, on window: NSWindow) async
    /// 進行中の操作を中止してよいかを確かめる（T49。GIT-09）
    func confirmAbort(_ operation: InProgressOperation, on window: NSWindow) async -> Bool
}

extension SourceControlPrompting {
    /// モデルに渡す問い合わせ。どれも `window` のシートとして出す
    func remotePrompts(for window: NSWindow) -> RemotePrompts {
        RemotePrompts(
            chooseRemote: { [self] remotes in await chooseRemote(remotes, on: window) },
            confirmForcePush: { [self] request in await confirmForcePush(request, on: window) },
            offerForcePush: { [self] request, error in await offerForcePush(request, error: error, on: window) }
        )
    }
}

/// `SourceControlPrompting` の実装（ウィンドウのシートの `NSAlert`）
struct SourceControlAlert: SourceControlPrompting {
    /// UI テストでボタンを探すための識別子（NFR-09）
    enum Identifier {
        static let forcePushConfirm = "force-push-confirm"
        static let forcePushCancel = "force-push-cancel"
        static let rejectedForcePush = "push-rejected-force-push"
        static let rejectedOK = "push-rejected-ok"
        static let remotePopUp = "push-remote-pop-up"
        static let abortConfirm = "operation-abort-confirm"
        static let abortCancel = "operation-abort-cancel"
    }

    func chooseRemote(_ remotes: [String], on window: NSWindow) async -> String? {
        let alert = NSAlert()
        alert.messageText = SourceControlPresentation.chooseRemoteTitle
        alert.informativeText = SourceControlPresentation.chooseRemoteText
        let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26), pullsDown: false)
        popUp.addItems(withTitles: remotes)
        popUp.setAccessibilityLabel(SourceControlPresentation.chooseRemoteLabel)
        popUp.setAccessibilityIdentifier(Identifier.remotePopUp)
        alert.accessoryView = popUp
        alert.addButton(withTitle: SourceControlPresentation.chooseRemoteButton)
        alert.addButton(withTitle: SourceControlPresentation.cancel)
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return nil }
        return popUp.titleOfSelectedItem
    }

    func confirmForcePush(_ request: PushRequest, on window: NSWindow) async -> Bool {
        await Self.makeForcePushAlert(request).beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    /// 強制プッシュの確認。「キャンセル」が既定（Return）で、「強制プッシュ」は破壊的な操作のボタン（既定にしない）
    static func makeForcePushAlert(_ request: PushRequest) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = SourceControlPresentation.forcePushConfirmationTitle(request)
        alert.informativeText = SourceControlPresentation.forcePushConfirmationText
        let cancel = alert.addButton(withTitle: SourceControlPresentation.cancel)
        cancel.keyEquivalent = "\r"
        cancel.setAccessibilityIdentifier(Identifier.forcePushCancel)
        let force = alert.addButton(withTitle: SourceControlPresentation.forcePushButton)
        force.keyEquivalent = ""
        force.hasDestructiveAction = true
        force.setAccessibilityIdentifier(Identifier.forcePushConfirm)
        return alert
    }

    func offerForcePush(_ request: PushRequest, error: any Error, on window: NSWindow) async -> Bool {
        await Self.makeRejectedAlert(error: error).beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    /// プッシュの拒否の知らせ。「OK」が既定で、「強制プッシュ…」を選ぶと確認へ進む。git の出力は「詳細を表示」で確かめられる
    static func makeRejectedAlert(error: any Error) -> NSAlert {
        var content = ErrorPresenter.gitContent(message: SourceControlPresentation.rejectedTitle, error: error)
        content.informativeText = SourceControlPresentation.rejectedText
        let alert = ErrorPresenter.makeAlert(content)
        let ok = alert.addButton(withTitle: SourceControlPresentation.ok)
        ok.setAccessibilityIdentifier(Identifier.rejectedOK)
        let force = alert.addButton(withTitle: SourceControlPresentation.forcePush)
        force.setAccessibilityIdentifier(Identifier.rejectedForcePush)
        return alert
    }

    func newBranchName(hint: String, on window: NSWindow, validate: @escaping @MainActor (String) async -> String?) async -> String? {
        let sheet = NewBranchSheetController(hint: hint, validate: validate)
        guard let sheetWindow = sheet.window else { return nil }
        let response = await window.beginSheet(sheetWindow)
        // シートを閉じるまで controller を保つ
        return response == .OK ? sheet.acceptedName : nil
    }

    func inform(message: String, informativeText: String, on window: NSWindow) async {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = message
        alert.informativeText = informativeText
        _ = await alert.beginSheetModal(for: window)
    }

    func confirmAbort(_ operation: InProgressOperation, on window: NSWindow) async -> Bool {
        await Self.makeAbortAlert(operation).beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    /// 進行中の操作の中止の確認（T49）。「キャンセル」が既定（Return）で、「中止」は破壊的な操作のボタン（既定にしない）。
    /// 設定（SET-05）によらず必ず出す（計画 2 の K7 が切れるのは変更の破棄の確認だけ）
    static func makeAbortAlert(_ operation: InProgressOperation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = OperationBannerPresentation.abortConfirmationTitle(operation)
        alert.informativeText = OperationBannerPresentation.abortConfirmationText
        let cancel = alert.addButton(withTitle: SourceControlPresentation.cancel)
        cancel.keyEquivalent = "\r"
        cancel.setAccessibilityIdentifier(Identifier.abortCancel)
        let abort = alert.addButton(withTitle: OperationBannerPresentation.abortButton)
        abort.keyEquivalent = ""
        abort.hasDestructiveAction = true
        abort.setAccessibilityIdentifier(Identifier.abortConfirm)
        return alert
    }
}

/// 新しいブランチの名前を受けるシート（T48）。
///
/// 見出し、名前の欄、どこから作るかの説明、問題の表示、「キャンセル」（Esc）と「作成」（既定、Return）からなる。
/// 「作成」は欄が空でないときだけ有効。押すと名前を確かめ、問題があればシートを閉じずに理由を出す
final class NewBranchSheetController: NSWindowController, NSTextFieldDelegate {
    /// UI テストで探すための識別子（NFR-09）
    static let windowIdentifier = "new-branch-sheet"
    static let fieldIdentifier = "new-branch-field"
    static let createButtonIdentifier = "new-branch-create"
    static let cancelButtonIdentifier = "new-branch-cancel"
    static let problemIdentifier = "new-branch-problem"

    let field = NSTextField()
    let problemLabel = NSTextField(wrappingLabelWithString: "")
    let createButton = NSButton(title: SourceControlPresentation.create, target: nil, action: nil)
    let cancelButton = NSButton(title: SourceControlPresentation.cancel, target: nil, action: nil)
    /// 受け付けた名前（「作成」で閉じたとき）
    private(set) var acceptedName: String?
    /// シートとして出していないときに、閉じ方を受け取る（テスト）
    var onEnd: ((NSApplication.ModalResponse) -> Void)?
    private let validate: @MainActor (String) async -> String?
    /// 確かめている最中の Task
    private(set) var validation: Task<Void, Never>?

    init(hint: String, validate: @escaping @MainActor (String) async -> String?) {
        self.validate = validate
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 160),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.title = SourceControlPresentation.newBranchTitle
        window.setAccessibilityIdentifier(Self.windowIdentifier)
        super.init(window: window)
        buildContent(in: window, hint: hint)
        updateCreateButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        validation?.cancel()
    }

    private func buildContent(in window: NSWindow, hint: String) {
        let titleLabel = NSTextField(labelWithString: SourceControlPresentation.newBranchTitle)
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        field.placeholderString = SourceControlPresentation.newBranchFieldLabel
        field.delegate = self
        field.setAccessibilityLabel(SourceControlPresentation.newBranchFieldLabel)
        field.setAccessibilityIdentifier(Self.fieldIdentifier)
        field.setAccessibilityHelp(hint)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let hintLabel = NSTextField(wrappingLabelWithString: hint)
        hintLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hintLabel.textColor = .secondaryLabelColor

        problemLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        problemLabel.textColor = .systemRed
        problemLabel.isHidden = true
        problemLabel.setAccessibilityIdentifier(Self.problemIdentifier)

        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityIdentifier(Self.cancelButtonIdentifier)
        createButton.target = self
        createButton.action = #selector(create(_:))
        createButton.keyEquivalent = "\r"
        createButton.setAccessibilityIdentifier(Self.createButtonIdentifier)

        let buttons = NSStackView(views: [cancelButton, createButton])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        cancelButton.widthAnchor.constraint(equalTo: createButton.widthAnchor).isActive = true
        cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true

        let stack = NSStackView(views: [titleLabel, field, hintLabel, problemLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.setCustomSpacing(16, after: problemLabel)
        stack.setCustomSpacing(16, after: hintLabel)
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 360),
            field.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            hintLabel.widthAnchor.constraint(equalTo: field.widthAnchor),
            problemLabel.widthAnchor.constraint(equalTo: field.widthAnchor),
            buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -20),
        ])
        window.contentView = content
        window.initialFirstResponder = field
    }

    // MARK: - 操作

    /// 「作成」（Return）。名前を確かめ、問題がなければ閉じる
    @objc func create(_ sender: Any?) {
        guard validation == nil else { return }
        let name = field.stringValue
        createButton.isEnabled = false
        validation = Task { [weak self] in
            guard let self else { return }
            let problem = await self.validate(name)
            self.validation = nil
            if let problem {
                self.showProblem(problem)
                self.updateCreateButton()
            } else {
                self.acceptedName = name
                self.end(.OK)
            }
        }
    }

    /// 「キャンセル」（Esc）
    @objc func cancel(_ sender: Any?) {
        validation?.cancel()
        validation = nil
        end(.cancel)
    }

    private func end(_ response: NSApplication.ModalResponse) {
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: response)
        } else {
            onEnd?(response)
        }
    }

    private func showProblem(_ problem: String) {
        problemLabel.stringValue = problem
        problemLabel.isHidden = false
        NSAccessibility.post(element: problemLabel, notification: .announcementRequested, userInfo: [
            .announcement: problem, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    // MARK: - 入力

    func controlTextDidChange(_ notification: Notification) {
        problemLabel.isHidden = true
        updateCreateButton()
    }

    private func updateCreateButton() {
        createButton.isEnabled = validation == nil && !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
