import AppKit
import WorkspaceKit

/// 文書 1 つの未保存の確認の答え
nonisolated enum UnsavedChangesDecision: Equatable {
    case save
    case dontSave
    case cancel
}

/// 未保存の文書が 2 つ以上のときの確認の答え（NSDocument の「変更内容を確認…」に倣う）
nonisolated enum UnsavedChangesReviewDecision: Equatable {
    /// 文書ごとに確かめる
    case review
    /// すべての変更を捨てる
    case discard
    case cancel
}

/// 未保存の文書が 2 つ以上のときの確認を出す場面
nonisolated enum UnsavedChangesReviewReason: Equatable {
    case closingWindow
    case quitting
}

/// 保存と閉じるときの確認、表せない文字の確認、保存の失敗の知らせを出す部品（設計書 2.2）。
/// ユニットテストでは画面に出さない偽物に差し替える
protocol UnsavedChangesPrompting {
    func confirmDiscardDrafts(count: Int, on window: NSWindow) async -> Bool
    /// 文書 1 つの確認（「保存」「保存しない」「キャンセル」）。`window` のシートで出す
    func askToSaveChanges(documentName: String, on window: NSWindow) async -> UnsavedChangesDecision
    /// 未保存の文書が 2 つ以上のときの確認。`window` があればそのシートで、なければアプリのモーダルで出す
    func askToReviewChanges(count: Int, reason: UnsavedChangesReviewReason, on window: NSWindow?) async -> UnsavedChangesReviewDecision
    /// 元のエンコーディングで表せない文字があるときの確認。「UTF-8 で保存」なら true
    func askToSaveAsUTF8(documentName: String, encoding: TextEncoding, on window: NSWindow) async -> Bool
    /// 保存の失敗を知らせる。閉じられるまで待つ
    func reportSaveFailure(_ content: ErrorPresenter.Content, on window: NSWindow) async
    /// エージェントへ送る前の保存を切っていて、未保存の文書があるときの確認（T75。計画 3 の M7）。`window` のシートで出す
    func askToSendWithUnsavedChanges(fileNames: [String], on window: NSWindow) async -> UnsavedDocumentsChoice
}

/// 確認を `NSAlert` で出す（設計書 2.2）。
///
/// ボタンは NSDocument の標準の確認と同じ並びにし、キーは明示的に付ける（訳した題では AppKit の自動の割り当てが効かない）。
/// - 文書 1 つ: 右から「保存」（既定。Return）、「キャンセル」（Esc）、「保存しない」（⌘D）
/// - 2 つ以上: 右から「変更内容を確認…」（既定。Return）、「キャンセル」（Esc）、「変更内容を破棄」（⌘D）
/// - 表せない文字: 「UTF-8 で保存」（既定。Return）、「キャンセル」（Esc）
struct UnsavedChangesAlert: UnsavedChangesPrompting {
    /// UI テストでボタンを探すための識別子（NFR-09）
    enum ButtonIdentifier {
        static let save = "unsaved-changes-save"
        static let cancel = "unsaved-changes-cancel"
        static let dontSave = "unsaved-changes-dont-save"
        static let review = "unsaved-changes-review"
        static let discard = "unsaved-changes-discard"
        static let saveAsUTF8 = "unrepresentable-characters-save-as-utf8"
        static let cancelSaveAsUTF8 = "unrepresentable-characters-cancel"
        static let saveAndSend = "unsaved-changes-save-and-send"
        static let sendWithoutSaving = "unsaved-changes-send-without-saving"
    }

    func askToSaveChanges(documentName: String, on window: NSWindow) async -> UnsavedChangesDecision {
        let response = await Self.makeSaveChangesAlert(documentName: documentName).beginSheetModal(for: window)
        return Self.saveChangesDecision(for: response)
    }

    func askToReviewChanges(count: Int, reason: UnsavedChangesReviewReason, on window: NSWindow?) async -> UnsavedChangesReviewDecision {
        let alert = Self.makeReviewChangesAlert(count: count, reason: reason)
        let response = if let window {
            await alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
        return Self.reviewDecision(for: response)
    }

    func askToSaveAsUTF8(documentName: String, encoding: TextEncoding, on window: NSWindow) async -> Bool {
        let alert = Self.makeSaveAsUTF8Alert(documentName: documentName, encoding: encoding)
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    func reportSaveFailure(_ content: ErrorPresenter.Content, on window: NSWindow) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = content.message
        alert.informativeText = content.informativeText
        _ = await alert.beginSheetModal(for: window)
    }

    func askToSendWithUnsavedChanges(fileNames: [String], on window: NSWindow) async -> UnsavedDocumentsChoice {
        let response = await Self.makeSendWithUnsavedChangesAlert(fileNames: fileNames).beginSheetModal(for: window)
        return Self.sendDecision(for: response)
    }

    func confirmDiscardDrafts(count: Int, on window: NSWindow) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Discard unsent review comments?")
        alert.informativeText = String(localized: "Closing this window will discard your unsent review comments (\(count)).")
        let keep = alert.addButton(withTitle: String(localized: "Return to Review"))
        keep.keyEquivalent = "\r"
        let discard = alert.addButton(withTitle: String(localized: "Discard Comments"))
        discard.hasDestructiveAction = true
        discard.keyEquivalent = ""
        return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    // MARK: - アラートの組み立て

    /// 送る前の未保存の確認（T75）。ボタンは 1 つ目が保存して送信、2 つ目がキャンセル、3 つ目が保存せずに送信
    static func makeSendWithUnsavedChangesAlert(fileNames: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = if fileNames.count == 1, let name = fileNames.first {
            String(
                localized: "Do you want to save the changes to “\(name)” before sending?",
                comment: "Title of the alert shown before sending to the agent when one file has unsaved changes. The argument is the file name"
            )
        } else {
            String(
                localized: "Do you want to save the changes to \(fileNames.count) files before sending?",
                comment: "Title of the alert shown before sending to the agent when files have unsaved changes. The argument is the number of files"
            )
        }
        let detail = String(
            localized: "If you send without saving, the agent reads the files as they are on disk.",
            comment: "Detail of the alert shown before sending to the agent with unsaved files"
        )
        alert.informativeText = fileNames.count > 1 ? "\(fileNames.formatted(.list(type: .and)))\n\n\(detail)" : detail
        let save = alert.addButton(withTitle: String(
            localized: "Save and Send",
            comment: "Default button of the alert shown before sending to the agent with unsaved files"
        ))
        save.setAccessibilityIdentifier(ButtonIdentifier.saveAndSend)
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\u{1b}"
        let send = alert.addButton(withTitle: String(
            localized: "Send Without Saving",
            comment: "Button of the alert shown before sending to the agent that sends without saving the files"
        ))
        send.setAccessibilityIdentifier(ButtonIdentifier.sendWithoutSaving)
        send.keyEquivalent = "d"
        send.keyEquivalentModifierMask = .command
        return alert
    }

    /// 送る前の確認の答え
    static func sendDecision(for response: NSApplication.ModalResponse) -> UnsavedDocumentsChoice {
        switch response {
        case .alertFirstButtonReturn: .saveAndSend
        case .alertThirdButtonReturn: .sendWithoutSaving
        default: .cancel
        }
    }

    /// 文書 1 つの確認。ボタンは 1 つ目が保存、2 つ目がキャンセル、3 つ目が保存しない
    static func makeSaveChangesAlert(documentName: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Do you want to save the changes you made to “\(documentName)”?",
            comment: "Title of the alert shown when closing a tab or window with unsaved changes. The argument is the file name"
        )
        alert.informativeText = String(
            localized: "Your changes will be lost if you don’t save them.",
            comment: "Detail of the alert shown when closing a tab or window with unsaved changes"
        )
        let save = alert.addButton(withTitle: String(localized: "Save", comment: "Button in the unsaved changes alert, and the File menu item"))
        save.setAccessibilityIdentifier(ButtonIdentifier.save)
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\u{1b}"
        let dontSave = alert.addButton(withTitle: String(localized: "Don’t Save", comment: "Button in the unsaved changes alert that discards the changes"))
        dontSave.setAccessibilityIdentifier(ButtonIdentifier.dontSave)
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = .command
        return alert
    }

    /// 未保存の文書が 2 つ以上のときの確認。ボタンは 1 つ目が確認、2 つ目がキャンセル、3 つ目が破棄
    static func makeReviewChangesAlert(count: Int, reason: UnsavedChangesReviewReason) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = switch reason {
        case .closingWindow:
            String(
                localized: "You have \(count) files with unsaved changes. Do you want to review these changes before closing the window?",
                comment: "Title of the alert shown when closing a window with two or more unsaved files. The argument is the number of files"
            )
        case .quitting:
            String(
                localized: "You have \(count) files with unsaved changes. Do you want to review these changes before quitting?",
                comment: "Title of the alert shown when quitting with two or more unsaved files. The argument is the number of files"
            )
        }
        alert.informativeText = String(
            localized: "If you don’t review your files, all your changes will be lost.",
            comment: "Detail of the alert shown when closing a window or quitting with two or more unsaved files"
        )
        let review = alert.addButton(withTitle: String(
            localized: "Review Changes…",
            comment: "Default button of the alert for two or more unsaved files. Asks about each file in turn"
        ))
        review.setAccessibilityIdentifier(ButtonIdentifier.review)
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\u{1b}"
        let discard = alert.addButton(withTitle: String(
            localized: "Discard Changes",
            comment: "Button of the alert for two or more unsaved files that discards all the changes"
        ))
        discard.setAccessibilityIdentifier(ButtonIdentifier.discard)
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        return alert
    }

    /// 表せない文字の確認。ボタンは 1 つ目が UTF-8 で保存、2 つ目がキャンセル
    static func makeSaveAsUTF8Alert(documentName: String, encoding: TextEncoding) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let encodingName = displayName(of: encoding)
        alert.messageText = String(
            localized: "“\(documentName)” contains characters that can’t be saved in \(encodingName).",
            comment: "Title of the alert shown when saving a file whose text can't be written in its encoding. The arguments are the file name and the encoding name, such as Shift_JIS"
        )
        alert.informativeText = String(
            localized: "To save your changes, save the file as UTF-8. The file will use UTF-8 from then on.",
            comment: "Detail of the alert shown when saving a file whose text can't be written in its encoding"
        )
        let save = alert.addButton(withTitle: String(
            localized: "Save as UTF-8",
            comment: "Default button of the alert shown when saving a file whose text can't be written in its encoding"
        ))
        save.setAccessibilityIdentifier(ButtonIdentifier.saveAsUTF8)
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancelSaveAsUTF8)
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }

    private static var cancelTitle: String {
        String(localized: "Cancel", comment: "Button that closes an alert without doing anything")
    }

    /// エンコーディングの名前。規格の名前なので訳さない
    static func displayName(of encoding: TextEncoding) -> String {
        switch encoding {
        case .utf8: "UTF-8"
        case .utf16LittleEndian: "UTF-16 LE"
        case .utf16BigEndian: "UTF-16 BE"
        case .shiftJIS: "Shift_JIS"
        case .eucJP: "EUC-JP"
        }
    }

    // MARK: - 応答

    /// ボタン以外で閉じたとき（シートが閉じられた）はキャンセルとして扱う（閉じない）
    static func saveChangesDecision(for response: NSApplication.ModalResponse) -> UnsavedChangesDecision {
        switch response {
        case .alertFirstButtonReturn: .save
        case .alertThirdButtonReturn: .dontSave
        default: .cancel
        }
    }

    static func reviewDecision(for response: NSApplication.ModalResponse) -> UnsavedChangesReviewDecision {
        switch response {
        case .alertFirstButtonReturn: .review
        case .alertThirdButtonReturn: .discard
        default: .cancel
        }
    }
}
