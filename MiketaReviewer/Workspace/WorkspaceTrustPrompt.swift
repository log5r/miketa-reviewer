import AppKit
import WorkspaceKit

/// フォルダを開くときの信頼の扱い（仕様 WS-07、設計書 2.2）
enum WorkspaceTrustPolicy {
    /// 記録を読み、記録がなければ確認する。判定は `store` に記録する
    case ask(store: WorkspaceTrustStore, prompter: any WorkspaceTrustPrompting)
    /// すべて信頼済みとして扱う。確認を出さず、記録を読み書きしない（DEBUG の起動引数 `-MiketaTrustWorkspaces`）
    case assumeTrusted
}

/// 信頼の確認を出す部品。ユニットテストでは画面に出さない偽物に差し替える
protocol WorkspaceTrustPrompting {
    /// `window` にシートを出せるか（画面に出ていて、しまわれていない）
    func canPresent(on window: NSWindow) -> Bool
    /// 初めて開くフォルダの確認。ボタンで選ばれなかったら（アプリの終了などでシートが閉じたら）nil
    func askForDecision(folderName: String, on window: NSWindow) async -> TrustDecision?
    /// 制限モードから信頼済みに切り替える前の確認。信頼するなら true
    func confirmTrust(folderName: String, on window: NSWindow) async -> Bool
    /// 信頼を取り消す前の確認（T34）。取り消すなら true。
    /// `interruptsAgent` が真（エージェントが作業中）なら、今のターンを中断してエージェントを終えることも書く（T76）
    func confirmRevoke(folderName: String, interruptsAgent: Bool, on window: NSWindow) async -> Bool
}

/// 信頼の確認を、ウィンドウのシート（`NSAlert`）で出す（設計書 2.2）。
///
/// - 初めて開くとき: 「制限モードで開く」（既定。Return）と「信頼する」。Esc に当たるボタンは置かない
///   （どちらを選んでもウィンドウは開いたままで、取り消す選択肢がないため）
/// - 信頼済みに切り替えるとき: 「信頼する」（既定。Return）と「キャンセル」（Esc）
/// - 信頼を取り消すとき（T34）: 「キャンセル」（既定。Return）と「信頼を取り消す」。取り消しは既定にしない
struct WorkspaceTrustAlert: WorkspaceTrustPrompting {
    /// UI テストでボタンを探すための識別子（NFR-09）
    enum ButtonIdentifier {
        static let restrictedMode = "trust-prompt-restricted-mode"
        static let trust = "trust-prompt-trust"
        static let confirmTrust = "trust-confirmation-trust"
        static let cancel = "trust-confirmation-cancel"
        static let revoke = "trust-revoke-revoke"
        static let revokeCancel = "trust-revoke-cancel"
    }

    func canPresent(on window: NSWindow) -> Bool {
        window.isVisible && !window.isMiniaturized && window.attachedSheet == nil
    }

    func askForDecision(folderName: String, on window: NSWindow) async -> TrustDecision? {
        let response = await Self.makeDecisionAlert(folderName: folderName).beginSheetModal(for: window)
        return Self.decision(for: response)
    }

    func confirmTrust(folderName: String, on window: NSWindow) async -> Bool {
        let response = await Self.makeConfirmationAlert(folderName: folderName).beginSheetModal(for: window)
        return response == .alertFirstButtonReturn
    }

    func confirmRevoke(folderName: String, interruptsAgent: Bool, on window: NSWindow) async -> Bool {
        let response = await Self.makeRevokeAlert(folderName: folderName, interruptsAgent: interruptsAgent).beginSheetModal(for: window)
        return response == .alertSecondButtonReturn
    }

    // MARK: - アラートの組み立て

    /// 初めて開くフォルダの確認。1 つ目のボタン（既定）が制限モード、2 つ目が信頼する
    static func makeDecisionAlert(folderName: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(
            localized: "Do you trust the files in “\(folderName)”?",
            comment: "Title of the alert shown when a folder is opened for the first time. The argument is the folder name"
        )
        alert.informativeText = [trustConsequences, restrictedModeExplanation].joined(separator: "\n\n")
        let restricted = alert.addButton(withTitle: String(
            localized: "Open in Restricted Mode",
            comment: "Default button of the alert shown when a folder is opened for the first time"
        ))
        restricted.setAccessibilityIdentifier(ButtonIdentifier.restrictedMode)
        let trust = alert.addButton(withTitle: String(
            localized: "Trust",
            comment: "Button in the trust alerts that trusts the folder"
        ))
        trust.setAccessibilityIdentifier(ButtonIdentifier.trust)
        // 「信頼する」は Return でも Esc でも選ばれないようにする（既定の割り当てはないが、明示する）
        trust.keyEquivalent = ""
        return alert
    }

    /// 信頼済みに切り替える前の確認。1 つ目のボタン（既定）が信頼する、2 つ目がキャンセル（Esc）
    static func makeConfirmationAlert(folderName: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(
            localized: "Trust “\(folderName)”?",
            comment: "Title of the alert shown before switching a folder from Restricted Mode to trusted. The argument is the folder name"
        )
        alert.informativeText = trustConsequences
        let trust = alert.addButton(withTitle: String(
            localized: "Trust",
            comment: "Button in the trust alerts that trusts the folder"
        ))
        trust.setAccessibilityIdentifier(ButtonIdentifier.confirmTrust)
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes an alert without doing anything"))
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }

    /// 信頼を取り消す前の確認（T34。設計書 2.2）。1 つ目のボタン（既定。Return）がキャンセル、2 つ目が取り消す。
    ///
    /// NSAlert は 1 つ目のボタンの既定のキーを題名の言語で変える（英語の「Cancel」は Esc、日本語は Return。実機、
    /// macOS 27）ので、キーは明示する
    static func makeRevokeAlert(folderName: String, interruptsAgent: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(
            localized: "Revoke trust in “\(folderName)”?",
            comment: "Title of the alert shown before revoking trust in a folder. The argument is the folder name"
        )
        let explanation = String(
            localized: "MiketaReviewer stops running Git in this folder and returns to Restricted Mode. Git operations you already started finish first. You’ll be asked again the next time you open the folder.",
            comment: "Explanation in the alert shown before revoking trust in a folder"
        )
        alert.informativeText = interruptsAgent ? [explanation, AgentStopAlert.revokeInterruptsAgent].joined(separator: "\n\n") : explanation
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes an alert without doing anything"))
        cancel.setAccessibilityIdentifier(ButtonIdentifier.revokeCancel)
        cancel.keyEquivalent = "\r"
        let revoke = alert.addButton(withTitle: String(
            localized: "Revoke Trust",
            comment: "Button in the alert that revokes trust in a folder"
        ))
        revoke.setAccessibilityIdentifier(ButtonIdentifier.revoke)
        revoke.keyEquivalent = ""
        revoke.hasDestructiveAction = true
        return alert
    }

    /// 信頼すると起きること（仕様 WS-07、4.5 の冒頭、10.1、10.2）
    static var trustConsequences: String {
        String(
            localized: "If you trust this folder, MiketaReviewer runs Git in it and lets you start coding agent sessions. Files in the folder, such as Git hooks and configuration, agent hooks, and MCP server settings, can then run any command automatically. Even reading the Git status can run them.",
            comment: "Explanation in the trust alerts of what trusting a folder allows"
        )
    }

    /// 制限モードでできることと、後から信頼する方法（仕様 WS-07）
    static var restrictedModeExplanation: String {
        String(
            localized: "In Restricted Mode, you can view and edit files, but MiketaReviewer doesn’t run Git, and you can’t start agent sessions. You can trust the folder later from the toolbar or the File menu.",
            comment: "Explanation of Restricted Mode in the alert shown when a folder is opened for the first time"
        )
    }

    /// 初めて開くときの確認の応答を判定にする。ボタン以外で閉じたときは nil（記録しない）
    static func decision(for response: NSApplication.ModalResponse) -> TrustDecision? {
        switch response {
        case .alertFirstButtonReturn: .restricted
        case .alertSecondButtonReturn: .trusted
        default: nil
        }
    }
}
