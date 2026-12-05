import Foundation

/// ファイルを開く要求（設計 2.5）。
///
/// 出す側（ツリー、クイックオープン、検索）は、どのタブに出るかを知らない。同じファイルが開いていればそのタブを選ぶ、
/// プレビュータブを置き換える、プレビューを固定にする、といった判断は受け手（T11 の開いている文書の一覧）が行う。
/// 開き方を足すとき（行を指定して開くなど）は、項目を既定値つきで足し、既存の呼び出しを変えない。
public struct FileOpenRequest: Sendable, Hashable {
    /// どう開くか（仕様 ED-10）
    public enum Presentation: Sendable, Hashable {
        /// プレビュータブ。ツリーのシングルクリックと、キーボードで選択を移したとき
        case preview
        /// 固定のタブ。ツリーのダブルクリックと ⌘↓
        case pinned
    }

    /// 開くファイル
    public var path: WorkspacePath
    /// 開き方
    public var presentation: Presentation
    /// 開いた後に、そのタブのエディタへフォーカスを移すか（クイックオープン。T20）。
    /// ツリーから開くときはフォーカスをツリーに残す（既定）
    public var movesFocusToEditor: Bool
    /// 開いた後に挿入位置を置く行（1 始まり）。指定すると、エディタへフォーカスも移す（会話のファイルの参照。T65）
    public var line: Int?
    /// 挿入位置を置く桁（1 始まり。UTF-16 の単位）。`line` があるときだけ使う
    public var column: Int?

    public init(path: WorkspacePath, presentation: Presentation, movesFocusToEditor: Bool = false, line: Int? = nil, column: Int? = nil) {
        self.path = path
        self.presentation = presentation
        self.movesFocusToEditor = movesFocusToEditor
        self.line = line
        self.column = column
    }
}

/// ファイルを開く要求の受け手（設計 2.5）。`WorkspaceSession.fileOpenHandler` に設定する
@MainActor
public protocol FileOpenRequestHandling: AnyObject {
    func handleOpenRequest(_ request: FileOpenRequest)
}
