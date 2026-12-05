import DiffCore
import Foundation

/// ガターの変更マーカー（T50。仕様 ED-07）の文言
nonisolated enum ChangeMarkerPresentation {
    /// ポップオーバーのボタン
    static var revertButtonTitle: String {
        String(localized: "Revert", comment: "Button in the popover of an editor gutter change marker that reverts the change to the HEAD version")
    }

    /// アンドゥのメニューに出る操作の名前（「“変更を元に戻す”を取り消す」）
    static var revertActionName: String {
        String(localized: "Revert Change", comment: "Undo action name for reverting a change from the editor gutter")
    }

    /// ポップオーバーの見出しと読み上げのラベル
    static var popoverTitle: String {
        String(localized: "Changes from HEAD", comment: "Title of the popover that shows the diff of a change marker in the editor gutter")
    }

    /// ソース管理のメニューの項目（キーボードと VoiceOver から開く入口）
    static var showChangeMenuTitle: String {
        String(localized: "Show Change for Current Line", comment: "Source Control menu item that shows the diff popover of the change marker at the insertion point")
    }

    /// VoiceOver のローターの名前
    static var rotorLabel: String {
        String(localized: "Changes", comment: "Name of the VoiceOver rotor that moves between changes from HEAD in the editor")
    }

    /// 印の読み上げ（ローターの項目、ポップオーバー）。行番号は 1 始まり
    /// - Parameter lineCount: エディタの行の数（`LineIndex.lineCount`）。削除の境界がファイルの末尾かを決める
    static func description(of marker: ChangeMarker, lineCount: Int) -> String {
        let first = marker.lines.lowerBound + 1
        let last = marker.lines.upperBound
        switch marker.kind {
        case .added:
            return first == last
                ? String(localized: "Added line \(first)", comment: "Description of a change marker for one added line. The argument is the line number")
                : String(localized: "Added lines \(first)–\(last)", comment: "Description of a change marker for added lines. The arguments are the first and last line numbers")
        case .modified:
            return first == last
                ? String(localized: "Changed line \(first)", comment: "Description of a change marker for one changed line. The argument is the line number")
                : String(localized: "Changed lines \(first)–\(last)", comment: "Description of a change marker for changed lines. The arguments are the first and last line numbers")
        case .deleted:
            let boundary = marker.lines.lowerBound
            if boundary > 0, boundary >= lineCount - 1 {
                return String(localized: "Lines deleted after line \(boundary)", comment: "Description of a change marker for lines deleted at the end of the file. The argument is the line number above the deletion")
            }
            return String(localized: "Lines deleted before line \(boundary + 1)", comment: "Description of a change marker for deleted lines. The argument is the line number below the deletion")
        }
    }
}
