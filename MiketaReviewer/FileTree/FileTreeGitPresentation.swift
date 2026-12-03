import AppKit
import WorkspaceKit

/// ファイルツリーの行の Git の状態の見せ方（T41。設計 2.5。仕様 FT-03、NFR-09）。
///
/// 状態は文字（バッジ）と読み上げの言葉でも示し、色だけに頼らない。無視は文字を出さず、名前を淡色にする。
/// 配下に変更があるフォルダは点を出す（Xcode のプロジェクトナビゲータに倣う）
nonisolated struct FileTreeGitDecoration: Equatable {
    /// 自身の状態（ファイル、または無視・未追跡のディレクトリ）
    var status: FileGitStatus?
    /// フォルダで、配下に変更（無視を除く）がある
    var containsChanges = false

    static let none = FileTreeGitDecoration()

    init(status: FileGitStatus? = nil, containsChanges: Bool = false) {
        self.status = status
        self.containsChanges = containsChanges
    }

    /// 表から `path` の見せ方を作る。フォルダだけが「変更を含む」になる
    init(map: FileGitStatusMap, path: WorkspacePath, isDirectory: Bool) {
        self.init(status: map.status(of: path), containsChanges: isDirectory && map.containsChanges(path))
    }

    /// 名前の右に出す文字。なければ nil
    var badge: String? {
        switch status {
        case .ignored?:
            nil
        case let status?:
            Self.letter(of: status)
        case nil:
            containsChanges ? "●" : nil
        }
    }

    /// 読み上げの値（状態の言葉）。状態がなければ nil
    var accessibilityValue: String? {
        if let status {
            return Self.name(of: status)
        }
        return containsChanges ? Self.containsChangesName : nil
    }

    /// 名前を淡色にするか（無視）
    var dimsName: Bool {
        status == .ignored
    }

    /// 名前と文字の色。nil なら標準の色（名前は `labelColor`、点は `secondaryLabelColor`）
    var tint: NSColor? {
        status.flatMap(Self.color(of:))
    }

    static func letter(of status: FileGitStatus) -> String? {
        switch status {
        case .modified: "M"
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .untracked: "?"
        case .conflicted: "U"
        case .ignored: nil
        }
    }

    /// 状態の色。変更・名前変更・コピーは橙、追加・未追跡は緑、削除・競合は赤。無視は色を付けない
    static func color(of status: FileGitStatus) -> NSColor? {
        switch status {
        case .modified, .renamed, .copied: .systemOrange
        case .added, .untracked: .systemGreen
        case .deleted, .conflicted: .systemRed
        case .ignored: nil
        }
    }

    static func name(of status: FileGitStatus) -> String {
        switch status {
        case .modified: String(localized: "Modified", comment: "Change status of a file")
        case .added: String(localized: "Added", comment: "Change status of a file")
        case .deleted: String(localized: "Deleted", comment: "Change status of a file")
        case .renamed: String(localized: "Renamed", comment: "Change status of a file")
        case .copied: String(localized: "Copied", comment: "Change status of a file")
        case .untracked: String(localized: "Untracked", comment: "Change status of a file Git doesn’t track")
        case .conflicted: String(localized: "Conflict", comment: "Git status of a file with a merge conflict, read by VoiceOver in the file tree")
        case .ignored: String(localized: "Ignored", comment: "Git status of a file Git ignores, read by VoiceOver in the file tree")
        }
    }

    static var containsChangesName: String {
        String(localized: "Contains Changes", comment: "Git status of a folder that has changed files inside, read by VoiceOver in the file tree")
    }
}
