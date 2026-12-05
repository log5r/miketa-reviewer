import AppKit
import DiffCore

/// 差分ビューの見せ方（T42。設計書 8.2。仕様 DF-07、NFR-09）。色、記号、読み上げのラベルを決める純粋な関数
nonisolated enum DiffPresentation {
    /// 片側の行の種類
    enum LineKind: Equatable {
        case context
        case added
        case removed
        /// 並列表示の詰め行
        case filler
    }

    // MARK: - 記号と色（DF-07）

    /// 行の先頭の記号。追加・削除は色に頼らず記号でも示す
    static func marker(for kind: LineKind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .context, .filler: ""
        }
    }

    /// 追加・削除の背景の不透明度
    static func backgroundAlpha(increasedContrast: Bool) -> CGFloat {
        increasedContrast ? 0.24 : 0.12
    }

    /// 片側の背景の色。文脈は nil（表の背景のまま）
    static func background(for kind: LineKind, increasedContrast: Bool) -> NSColor? {
        let alpha = backgroundAlpha(increasedContrast: increasedContrast)
        return switch kind {
        case .added: translucent(.systemGreen, alpha: alpha)
        case .removed: translucent(.systemRed, alpha: alpha)
        case .context, .filler: nil
        }
    }

    /// セマンティックカラーを半透明にする。外観ごとに解決し直す。
    /// `withAlphaComponent(_:)` は、呼んだときの外観で色を固定する（ダークに切り替えてもライトの色のまま。実機、macOS 27.0.1）
    static func translucent(_ color: NSColor, alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var resolved = color
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.withAlphaComponent(alpha)
            }
            return resolved
        }
    }

    /// 行内差分の強調の背景の不透明度（行の背景より強くする。DF-02）
    static func inlineChangeAlpha(increasedContrast: Bool) -> CGFloat {
        increasedContrast ? 0.5 : 0.35
    }

    /// 行内差分の強調の背景（T44）。文脈と詰め行は nil
    static func inlineChangeBackground(for kind: LineKind, increasedContrast: Bool) -> NSColor? {
        let alpha = inlineChangeAlpha(increasedContrast: increasedContrast)
        return switch kind {
        case .added: translucent(.systemGreen, alpha: alpha)
        case .removed: translucent(.systemRed, alpha: alpha)
        case .context, .filler: nil
        }
    }

    /// 記号の色
    static func markerColor(for kind: LineKind) -> NSColor {
        switch kind {
        case .added: .systemGreen
        case .removed: .systemRed
        case .context, .filler: .secondaryLabelColor
        }
    }

    /// 見出しと折りたたみの行の背景
    static var headerBackground: NSColor { translucent(.quaternaryLabelColor, alpha: 0.5) }

    /// 詰め行の斜線の色
    static var fillerStroke: NSColor { .separatorColor }

    /// 表示の設定（「コントラストを上げる」「カラーで区別しない」）
    struct DisplayOptions: Equatable {
        var increasedContrast = false
        var differentiateWithoutColor = false

        static var current: DisplayOptions {
            let workspace = NSWorkspace.shared
            return DisplayOptions(
                increasedContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
                differentiateWithoutColor: workspace.accessibilityDisplayShouldDifferentiateWithoutColor
            )
        }
    }

    // MARK: - 読み上げ（NFR-09）

    /// 行番号（1 始まりで表示する）
    static func lineNumber(_ line: Int?) -> String {
        line.map { String($0 + 1) } ?? ""
    }

    /// 行の読み上げのラベル
    /// - Parameters:
    ///   - oldText, newText: 行番号から本文を引く
    ///   - title: ファイル見出しの文字
    static func accessibilityLabel(
        for row: DiffRow,
        title: String,
        oldText: (Int) -> String,
        newText: (Int) -> String,
        oldLineWithoutBreak: Int? = nil,
        newLineWithoutBreak: Int? = nil
    ) -> String {
        func noBreak(old: Int?, new: Int?) -> String {
            let missing = (old != nil && old == oldLineWithoutBreak) || (new != nil && new == newLineWithoutBreak)
            return missing ? String(localized: ", No Newline at End", comment: "Appended to the VoiceOver label of a diff line that has no line break at the end of the file. Starts with a comma") : ""
        }
        func side(_ kind: LineKind, line: Int, text: String) -> String {
            let number = lineNumber(line)
            return switch kind {
            case .added:
                String(localized: "Added, line \(number): \(text)", comment: "VoiceOver label of an added line in a diff. The arguments are the line number and the text")
            case .removed:
                String(localized: "Removed, line \(number): \(text)", comment: "VoiceOver label of a removed line in a diff. The arguments are the line number and the text")
            case .context, .filler:
                String(localized: "Unchanged, line \(number): \(text)", comment: "VoiceOver label of an unchanged line in a diff. The arguments are the line number and the text")
            }
        }

        switch row {
        case .fileHeader:
            return title
        case .comment:
            // コメントの行のセルが題と本文から付ける（T71）
            return ""
        case .collapsed(let gap):
            return collapsedLabel(count: gap.old.count)
        case .hunkHeader(let hunk):
            return String(localized: "Hunk, \(hunk.header)", comment: "VoiceOver label of a hunk header row in a diff. The argument is the header such as @@ -1,7 +1,8 @@")
        case .context(let old, let new):
            let text = newText(new)
            if old == new {
                return side(.context, line: new, text: text) + noBreak(old: old, new: new)
            }
            let label = String(
                localized: "Unchanged, old line \(lineNumber(old)), new line \(lineNumber(new)): \(text)",
                comment: "VoiceOver label of an unchanged line whose line numbers differ between the two sides. The arguments are the old and new line numbers and the text"
            )
            return label + noBreak(old: old, new: new)
        case .removed(let old):
            return side(.removed, line: old, text: oldText(old)) + noBreak(old: old, new: nil)
        case .added(let new):
            return side(.added, line: new, text: newText(new)) + noBreak(old: nil, new: new)
        case .pair(let old, let new):
            let removed = old.map { side(.removed, line: $0, text: oldText($0)) + noBreak(old: $0, new: nil) }
            let added = new.map { side(.added, line: $0, text: newText($0)) + noBreak(old: nil, new: $0) }
            guard let removed, let added else { return removed ?? added ?? "" }
            return String(
                localized: "\(removed). \(added)",
                comment: "VoiceOver label of a side-by-side diff row that has a removed line and an added line. The arguments are the labels of the two sides"
            )
        }
    }

    static func collapsedLabel(count: Int) -> String {
        String(localized: "\(count) unchanged lines hidden", comment: "Collapsed row in a diff. The argument is the number of hidden lines")
    }

    static func expandTitle(_ direction: DiffExpansionDirection) -> String {
        switch direction {
        case .up: String(localized: "Expand Up", comment: "Button in a collapsed diff row that shows more unchanged lines above the next hunk")
        case .down: String(localized: "Expand Down", comment: "Button in a collapsed diff row that shows more unchanged lines below the previous hunk")
        case .all: String(localized: "Expand All", comment: "Button in a collapsed diff row that shows all hidden unchanged lines")
        }
    }

    static func expandSymbol(_ direction: DiffExpansionDirection) -> String {
        switch direction {
        case .up: "arrow.up"
        case .down: "arrow.down"
        case .all: "arrow.up.and.down"
        }
    }

    // MARK: - コマンド

    /// レイアウトを切り替えるコマンドの題名（次に切り替える先）
    static func toggleLayoutTitle(current: DiffLayout) -> String {
        switch current {
        case .sideBySide: String(localized: "Show Diff Inline", comment: "View menu item that switches the diff to the inline layout")
        case .inline: String(localized: "Show Diff Side by Side", comment: "View menu item that switches the diff to the side-by-side layout")
        }
    }

    static var layoutToolbarLabel: String {
        String(localized: "Diff Layout", comment: "Toolbar item that switches the diff between side-by-side and inline")
    }

    // MARK: - 移動（T45。DF-06）

    static var nextChangeTitle: String {
        String(localized: "Next Change", comment: "View menu item that moves to the next change in the diff, continuing to the next changed file")
    }

    static var previousChangeTitle: String {
        String(localized: "Previous Change", comment: "View menu item that moves to the previous change in the diff, continuing to the previous changed file")
    }

    static var nextFileTitle: String {
        String(localized: "Next Changed File", comment: "View menu item that opens the diff of the next file in the Changes navigator")
    }

    static var previousFileTitle: String {
        String(localized: "Previous Changed File", comment: "View menu item that opens the diff of the previous file in the Changes navigator")
    }

    /// 変更へ移ったときに VoiceOver に知らせる文
    static func changePosition(_ number: Int, of count: Int) -> String {
        String(
            localized: "Change \(number) of \(count)",
            comment: "VoiceOver announcement after moving to a change in a diff. The arguments are the position of the change and the number of changes"
        )
    }
}
