import AppKit

/// エージェントが作業中のときに確かめる場面（T76。計画 3 の M8）
nonisolated enum AgentStopReason: Equatable {
    case closingWindow
    /// 終了。値は作業中のウィンドウの数
    case quitting(count: Int)
}

/// エージェントが作業中のときに、閉じる・終了する前に確かめる部品（T76。設計書 2.2 の「エージェントの終了」）。
/// ユニットテストでは画面に出さない偽物に差し替える
protocol AgentStopPrompting {
    /// 続けるなら true。`window` があればそのシートで、なければアプリのモーダルで出す
    func confirmStop(_ reason: AgentStopReason, on window: NSWindow?) async -> Bool
}

/// 確認を `NSAlert` で出す。ボタンは「閉じる」（終了では「終了」。既定。Return）と「キャンセル」（Esc）
struct AgentStopAlert: AgentStopPrompting {
    /// UI テストでボタンを探すための識別子（NFR-09）
    enum ButtonIdentifier {
        static let stop = "agent-stop-confirm"
        static let cancel = "agent-stop-cancel"
    }

    func confirmStop(_ reason: AgentStopReason, on window: NSWindow?) async -> Bool {
        let alert = Self.makeAlert(reason)
        let response = if let window {
            await alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
        return response == .alertFirstButtonReturn
    }

    static func makeAlert(_ reason: AgentStopReason) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let stopTitle: String
        switch reason {
        case .closingWindow:
            alert.messageText = String(
                localized: "The agent is working. Do you want to close the window?",
                comment: "Title of the alert shown when closing a window while the agent is working"
            )
            stopTitle = String(localized: "Close", comment: "Button in the alert shown when closing a window while the agent is working")
        case .quitting(let count):
            alert.messageText = if count > 1 {
                String(
                    localized: "Agents are working in \(count) windows. Do you want to quit MiketaReviewer?",
                    comment: "Title of the alert shown when quitting while agents are working in two or more windows. The argument is the number of windows"
                )
            } else {
                String(
                    localized: "The agent is working. Do you want to quit MiketaReviewer?",
                    comment: "Title of the alert shown when quitting while the agent is working"
                )
            }
            stopTitle = String(localized: "Quit", comment: "Button in the alert shown when quitting while the agent is working")
        }
        alert.informativeText = String(
            localized: "The current turn is interrupted and the agent stops. You can resume the session the next time you open the folder.",
            comment: "Explanation in the alert shown when closing a window or quitting while the agent is working"
        )
        let stop = alert.addButton(withTitle: stopTitle)
        stop.setAccessibilityIdentifier(ButtonIdentifier.stop)
        stop.keyEquivalent = "\r"
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes an alert without doing anything"))
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }

    /// 信頼を取り消す確認に足す文（T76）
    static var revokeInterruptsAgent: String {
        String(
            localized: "The agent’s current turn is interrupted and the agent stops.",
            comment: "Added to the alert shown before revoking trust in a folder while the agent is working"
        )
    }
}
