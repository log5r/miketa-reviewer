import AppKit
import GitKit
import WorkspaceKit
import os

/// 進行中の操作のバナーと「ソース管理」のメニューの続行・スキップ・中止（T49。設計書 2.3 の「進行中の操作のバナー」。仕様 GIT-09）
extension WorkspaceWindowController {
    /// ソース管理 > リベースを続行 など、バナーの「続行」。マージでは「マージをコミット…」で、コミットの入力欄へ移る（K12）
    @objc func continueInProgressOperation(_ sender: Any?) {
        performOperationCommand(.continue)
    }

    /// ソース管理 > このコミットをスキップ、バナーの「スキップ」
    @objc func skipInProgressOperation(_ sender: Any?) {
        performOperationCommand(.skip)
    }

    /// ソース管理 > リベースを中止… など、バナーの「中止…」。必ず確かめる
    @objc func abortInProgressOperation(_ sender: Any?) {
        performOperationCommand(.abort)
    }

    /// いまのバナーの中身。信頼済みで読み込み済みで、進行中の操作があるときだけ
    var operationBannerContent: OperationBannerContent? {
        guard session.isTrusted else { return nil }
        return OperationBannerContent.make(
            status: session.remote.inProgressOperation,
            blocker: { [self] action in operationBlocker(for: action) },
            canCommit: canShowCommitMessage && sourceControlTask == nil && session.remote.activity == .idle
        )
    }

    /// 指示を出せない理由。ウィンドウがほかのブランチ・リモートの操作を進めている（シートの途中を含む）ときも不可
    func operationBlocker(for action: OperationAction) -> OperationControlBlocker? {
        guard session.isTrusted else { return .unavailable }
        let blocker = session.remote.blocker(for: action)
        if blocker == nil, sourceControlTask != nil { return .busy }
        return blocker
    }

    /// バナーを、いまの状態に合わせる。本文が変わったら読み上げで知らせる（NFR-09）
    func updateOperationBanner() {
        let banner = splitViewController.operationBanner
        if banner.onCommand == nil {
            banner.onCommand = { [weak self] command in self?.performOperationCommand(command) }
        }
        let content = operationBannerContent
        guard banner.apply(content), let content, let window else { return }
        NSAccessibility.post(
            element: window,
            notification: .announcementRequested,
            userInfo: [.announcement: content.message, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }

    /// バナーのボタンとメニューの項目の処理
    func performOperationCommand(_ command: OperationBannerContent.Command) {
        guard let content = operationBannerContent,
              let button = content.buttons.first(where: { $0.command == command }), button.isEnabled,
              let window else { return }
        let operation = content.operation
        if command == .continue, operation == .merge {
            showCommitMessage(nil)
            return
        }
        let action = command.operationAction
        let remote = session.remote
        let prompter = sourceControlPrompter
        sourceControlTask = Task { [weak self] in
            if action == .abort, !(await prompter.confirmAbort(operation, on: window)) {
                self?.sourceControlTask = nil
                return
            }
            do {
                // 確認の間にコミットなどが始まっていれば、モデルが断る（RemoteOperationError.busy）
                try await remote.control(action)
            } catch {
                Self.sourceControlLogger.error("Controlling an operation in progress failed: \(String(describing: error), privacy: .private)")
                if let content = ErrorPresenter.content(forOperation: operation, action: action, error: error) {
                    ErrorPresenter().present(content, for: window)
                }
            }
            self?.sourceControlTask = nil
        }
    }

    /// 「ソース管理」のメニューの項目。名前をいまの操作に合わせ、できなければ理由をヘルプタグに出す
    func validateOperationItem(_ menuItem: NSMenuItem) -> Bool {
        let command: OperationBannerContent.Command = switch menuItem.action {
        case #selector(continueInProgressOperation(_:)): .continue
        case #selector(skipInProgressOperation(_:)): .skip
        default: .abort
        }
        let content = operationBannerContent
        menuItem.title = OperationBannerPresentation.menuTitle(command, operation: content?.operation)
        guard let button = content?.buttons.first(where: { $0.command == command }) else {
            // 操作がない。マージのスキップのように、その操作に項目がないときは理由を出さない
            menuItem.toolTip = content == nil ? OperationBannerPresentation.reason(.unavailable) : nil
            return false
        }
        menuItem.toolTip = button.isEnabled ? nil : button.help
        return button.isEnabled
    }
}
