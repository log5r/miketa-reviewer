import AppKit

/// ファイル操作（T14）の確認と失敗の知らせを出す部品（設計書 2.5）。ユニットテストでは画面に出さない偽物に差し替える
protocol FileOperationPrompting {
    /// 未保存の変更がある文書にかかる項目を、ゴミ箱に入れるかの確認（NFR-06）。入れるなら true。`window` のシートで出す
    ///
    /// - Parameters:
    ///   - itemNames: ゴミ箱に入れる項目の名前（表示順）
    ///   - unsavedDocumentNames: 未保存の変更がある文書の名前（タブの並び順）
    func confirmMoveToTrash(itemNames: [String], unsavedDocumentNames: [String], on window: NSWindow) async -> Bool
    /// 失敗を知らせる。閉じられるまで待つ
    func reportFailure(_ content: ErrorPresenter.Content, on window: NSWindow) async
}

/// 確認と失敗の知らせを `NSAlert` のシートで出す（設計書 2.5）。
///
/// ゴミ箱に入れる確認のボタンは「ゴミ箱に入れる」（既定。Return）、「キャンセル」（Esc）。
/// キーは明示的に付ける（訳した題では AppKit の自動の割り当てが効かない）
struct FileOperationAlert: FileOperationPrompting {
    /// UI テストでボタンを探すための識別子（NFR-09）
    enum ButtonIdentifier {
        static let moveToTrash = "file-operation-move-to-trash"
        static let cancel = "file-operation-cancel"
    }

    func confirmMoveToTrash(itemNames: [String], unsavedDocumentNames: [String], on window: NSWindow) async -> Bool {
        let alert = Self.makeMoveToTrashAlert(itemNames: itemNames, unsavedDocumentNames: unsavedDocumentNames)
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    func reportFailure(_ content: ErrorPresenter.Content, on window: NSWindow) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = content.message
        alert.informativeText = content.informativeText
        _ = await alert.beginSheetModal(for: window)
    }

    /// ゴミ箱に入れる確認。ボタンは 1 つ目がゴミ箱に入れる、2 つ目がキャンセル
    static func makeMoveToTrashAlert(itemNames: [String], unsavedDocumentNames: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = FileOperationStrings.moveToTrashQuestion(itemNames: itemNames)
        alert.informativeText = FileOperationStrings.unsavedChangesInTrash(documentNames: unsavedDocumentNames)
        let move = alert.addButton(withTitle: FileCommandTitles.moveToTrash)
        move.setAccessibilityIdentifier(ButtonIdentifier.moveToTrash)
        move.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", comment: "Button that closes an alert without doing anything"))
        cancel.setAccessibilityIdentifier(ButtonIdentifier.cancel)
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }
}

/// ファイル操作でユーザーに見せる文字列（設計書 9 章）。パッケージは文字列を持たないので、ここから渡す
enum FileOperationStrings {
    /// 新規ファイルの既定の名前（Finder の「名称未設定フォルダ」に合わせる）
    static var untitledFile: String {
        String(localized: "untitled file", comment: "Default name of a new file created from the file tree. Matches Finder's “untitled folder”")
    }

    /// 新規フォルダの既定の名前（Finder と同じ）
    static var untitledFolder: String {
        String(localized: "untitled folder", comment: "Default name of a new folder created from the file tree. Same as Finder")
    }

    /// 複製の名前に足す語（Finder と同じ。「a copy.txt」「a copy 2.txt」）
    static var copyWord: String {
        String(localized: "copy", comment: "Word added to the name of a duplicated file, as in “a copy.txt”. Same as Finder")
    }

    /// 名前の編集欄の VoiceOver のラベル
    static var nameFieldLabel: String {
        String(localized: "Name", comment: "Accessibility label of the text field for renaming an item in the file tree")
    }

    /// ゴミ箱に入れる確認の題
    static func moveToTrashQuestion(itemNames: [String]) -> String {
        if itemNames.count == 1, let name = itemNames.first {
            return String(
                localized: "Do you want to move “\(name)” to the Trash?",
                comment: "Title of the alert shown before moving an item with unsaved changes to the Trash. The argument is the item name"
            )
        }
        return String(
            localized: "Do you want to move \(itemNames.count) items to the Trash?",
            comment: "Title of the alert shown before moving items with unsaved changes to the Trash. The argument is the number of items"
        )
    }

    /// ゴミ箱に入れる確認の詳細。未保存の変更がある文書を挙げる
    static func unsavedChangesInTrash(documentNames: [String]) -> String {
        if documentNames.count == 1, let name = documentNames.first {
            return String(
                localized: "“\(name)” has unsaved changes. The changes aren’t saved to the file in the Trash.",
                comment: "Detail of the alert shown before moving an item with unsaved changes to the Trash. The argument is the file name"
            )
        }
        return String(
            localized: "\(documentNames.count) files have unsaved changes. The changes aren’t saved to the files in the Trash.",
            comment: "Detail of the alert shown before moving items with unsaved changes to the Trash. The argument is the number of files"
        )
    }
}
