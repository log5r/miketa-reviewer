import AgentClaudeCode
import AgentKit
import AppKit
import DiffCore
import GitCLI
import SwiftUI

/// 設定ウィンドウのペイン（設計書 2.3。仕様 SET-01〜SET-06）。並びがツールバーの並びになる。
///
/// 項目のないペインは置かない。後のフェーズでペインを足すときは、場合を足し、SwiftUI のビューを作って
/// `makeContentView(context:)` に足し、項目を `AppSettings` に足す。
enum SettingsPane: String, CaseIterable {
    case general
    case editor
    case diff
    case git
    case agent

    /// ペインの中身の幅（すべてのペインで同じにし、切り替えで高さだけが変わるようにする）
    static let contentWidth: CGFloat = 520

    /// ツールバーの項目名とウィンドウのタイトル
    var title: String {
        switch self {
        case .general: SettingsStrings.generalPane
        case .editor: SettingsStrings.editorPane
        case .diff: SettingsStrings.diffPane
        case .git: SettingsStrings.gitPane
        case .agent: SettingsStrings.agentPane
        }
    }

    /// ツールバーの項目の画像（SF Symbols）
    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .editor: "pencil"
        case .diff: "plusminus"
        case .git: "arrow.triangle.branch"
        case .agent: "bubble.left.and.text.bubble.right"
        }
    }

    /// ペインの中身。幅を揃え、上端に寄せる（ウィンドウの大きさが変わる間に中身が動かない）
    @MainActor
    func makeContentView(context: SettingsPaneContext) -> AnyView {
        let content: AnyView = switch self {
        case .general: AnyView(GeneralSettingsView(settings: context.settings))
        case .editor: AnyView(EditorSettingsView(settings: context.settings, chooseFont: context.chooseFont))
        case .diff: AnyView(DiffSettingsView(settings: context.settings))
        case .git: AnyView(GitSettingsView(settings: context.settings, status: context.gitStatus, chooseGit: context.chooseGit))
        case .agent: AnyView(AgentSettingsView(settings: context.settings, status: context.agentStatus, chooseClaude: context.chooseClaude))
        }
        return AnyView(
            content
                .padding(.horizontal, 32)
                .padding(.vertical, 20)
                .frame(width: Self.contentWidth)
                .frame(maxHeight: .infinity, alignment: .top)
        )
    }
}

/// ペインの中身が使うもの
@MainActor
struct SettingsPaneContext {
    let settings: AppSettings
    /// 「変更…」。標準のフォントパネルを出す
    let chooseFont: () -> Void
    /// 解決した git（「Git」のペイン。T52）
    let gitStatus: GitExecutableStatus
    /// 「選択…」。git の実行ファイルを選ぶパネルを出す（T52）
    let chooseGit: () -> Void
    /// 解決した `claude` とシェル環境（「エージェント」のペイン。T75）
    let agentStatus: AgentExecutableStatus
    /// 「選択…」。`claude` の実行ファイルを選ぶパネルを出す（T75）
    let chooseClaude: () -> Void
}

/// 外観の項目の名前
extension AppAppearance {
    var title: String {
        switch self {
        case .system: String(localized: "System", comment: "Appearance option in Settings that follows the system appearance")
        case .light: String(localized: "Light", comment: "Appearance option in Settings")
        case .dark: String(localized: "Dark", comment: "Appearance option in Settings")
        }
    }
}

extension EditorFont {
    /// 設定ウィンドウに出す名前と大きさ（例: 「SF Mono 13」「Menlo Regular 11」）
    var displayText: String {
        let fontName = name.flatMap { NSFont(name: $0, size: size)?.displayName } ?? SettingsStrings.systemMonospacedFont
        let sizeText = Double(size).formatted(.number.precision(.fractionLength(0...1)))
        return String(localized: "\(fontName) \(sizeText)", comment: "Editor font in Settings. The arguments are the font name and the point size")
    }
}

/// 差分の既定のレイアウトの項目の名前（T52）
extension DiffLayout {
    var settingsTitle: String {
        switch self {
        case .sideBySide: String(localized: "Side by Side", comment: "Default diff layout option in Settings")
        case .inline: String(localized: "Inline", comment: "Default diff layout option in Settings")
        }
    }
}

/// 行内差分の粒度の項目の名前（T52）
extension InlineGranularity {
    var settingsTitle: String {
        switch self {
        case .word: String(localized: "Word", comment: "Inline diff granularity option in Settings")
        case .character: String(localized: "Character", comment: "Inline diff granularity option in Settings")
        }
    }
}

/// 行単位のステージの並びの項目の名前（T52。仕様 DF-15）
extension IndexEdit.LineOrder {
    var settingsTitle: String {
        switch self {
        case .paired: String(localized: "Swap Line by Line", comment: "Line staging order option in Settings (default). Old and new lines are interleaved so a selected row swaps sides")
        case .keptLinesFirst: String(localized: "Match git gui", comment: "Line staging order option in Settings that puts all kept lines first, like git gui")
        }
    }
}

/// 設定ウィンドウの文字列（メニューとテストで共有する）
enum SettingsStrings {
    static var menuItem: String {
        String(localized: "Settings…", comment: "App menu item (Command-Comma) that opens the Settings window")
    }

    static var generalPane: String {
        String(localized: "General", comment: "Settings pane and the title of the Settings window while the pane is selected")
    }

    static var editorPane: String {
        String(localized: "Editor", comment: "Accessibility label of the center area of the window, and the Editor pane of Settings")
    }

    static var appearanceLabel: String {
        String(localized: "Appearance:", comment: "Label of the appearance pop-up button in Settings")
    }

    static var autosaveLabel: String {
        String(localized: "Autosave:", comment: "Label of the autosave option in Settings")
    }

    static var autosaveWhenInactive: String {
        String(localized: "When the window becomes inactive", comment: "Checkbox in Settings that saves files when the window or the app becomes inactive")
    }

    static var autosaveExplanation: String {
        String(
            localized: "Saves files with unsaved changes when you switch to another app or window.",
            comment: "Explanation below the autosave checkbox in Settings"
        )
    }

    static var fontLabel: String {
        String(localized: "Font:", comment: "Label of the editor font in Settings")
    }

    static var changeFont: String {
        String(localized: "Change…", comment: "Button in Settings that opens the Fonts window to choose the editor font")
    }

    static var useDefaultFont: String {
        String(localized: "Use Default", comment: "Button in Settings that restores the default editor font and size")
    }

    static var systemMonospacedFont: String {
        String(localized: "SF Mono", comment: "Name of the system monospaced font, the default editor font, in Settings")
    }

    static var tabWidthLabel: String {
        String(localized: "Tab width:", comment: "Label of the tab width field in Settings")
    }

    static var tabWidth: String {
        String(localized: "Tab width", comment: "Accessibility label of the tab width field and stepper in Settings")
    }

    static var spaces: String {
        String(localized: "spaces", comment: "Unit after the tab width field in Settings")
    }

    static var tabWidthExplanation: String {
        String(
            localized: "Also used as the number of spaces the Tab key inserts in files whose indentation can’t be detected.",
            comment: "Explanation below the tab width field in Settings"
        )
    }

    static var lineWrappingLabel: String {
        String(localized: "Line wrapping:", comment: "Label of the line wrapping option in Settings")
    }

    static var wrapLines: String {
        String(localized: "Wrap lines", comment: "Checkbox in Settings that wraps lines in editors")
    }

    static var wrapLinesExplanation: String {
        String(
            localized: "View > Wrap Lines changes only the editor you’re using.",
            comment: "Explanation below the line wrapping checkbox in Settings. View > Wrap Lines is the menu item"
        )
    }

    static var autosaveBeforeAgentMessage: String {
        String(localized: "Before sending to the agent", comment: "Checkbox in Settings that saves files before a message is sent to the agent")
    }

    static var autosaveBeforeAgentMessageExplanation: String {
        String(
            localized: "Saves files with unsaved changes so the agent reads what you see. If this is off, you’re asked before sending.",
            comment: "Explanation below the checkbox in Settings that saves files before sending to the agent"
        )
    }

    // MARK: - 差分（T52。SET-04）

    static var diffPane: String {
        String(localized: "Diff", comment: "Settings pane and the title of the Settings window while the pane is selected")
    }

    static var diffLayoutLabel: String {
        String(localized: "Default layout:", comment: "Label of the default diff layout pop-up button in Settings")
    }

    static var diffLayoutExplanation: String {
        String(
            localized: "View > Show Diff Inline changes only the diff you’re viewing.",
            comment: "Explanation below the default diff layout in Settings. View > Show Diff Inline is the menu item"
        )
    }

    static var diffContextLabel: String {
        String(localized: "Context:", comment: "Label of the number of context lines in a diff in Settings")
    }

    static var diffContextLines: String {
        String(localized: "Context lines", comment: "Accessibility label of the context lines field and stepper in Settings")
    }

    static var lines: String {
        String(localized: "lines", comment: "Unit after the context lines field in Settings")
    }

    static var diffContextExplanation: String {
        String(
            localized: "The number of unchanged lines shown around each change.",
            comment: "Explanation below the context lines field in Settings"
        )
    }

    static var inlineGranularityLabel: String {
        String(localized: "Highlight changes by:", comment: "Label of the inline diff granularity pop-up button in Settings")
    }

    static var inlineGranularityExplanation: String {
        String(
            localized: "How changes within a line are highlighted.",
            comment: "Explanation below the inline diff granularity in Settings"
        )
    }

    // MARK: - Git（T52。SET-05）

    static var gitPane: String {
        String(localized: "Git", comment: "Settings pane and the title of the Settings window while the pane is selected")
    }

    static var gitExecutableLabel: String {
        String(localized: "Git:", comment: "Label of the Git executable in Settings")
    }

    static var locatingGit: String {
        String(localized: "Looking for Git…", comment: "Shown in Settings while looking for the Git executable")
    }

    static var chooseGit: String {
        String(localized: "Choose…", comment: "Button in Settings that opens a panel to choose the Git executable")
    }

    static var useDefaultGit: String {
        String(localized: "Find Automatically", comment: "Button in Settings that stops using the chosen Git executable and looks for Git instead")
    }

    static var gitExecutableExplanation: String {
        String(
            localized: "If you don’t choose one, MiketaReviewer uses the first Git on your login shell’s PATH, then /usr/bin/git. Git \(GitVersion.minimum.description) or later is required.",
            comment: "Explanation below the Git executable in Settings. The argument is the minimum Git version"
        )
    }

    static var chooseGitPanelMessage: String {
        String(localized: "Choose the Git executable to use.", comment: "Message of the panel that chooses the Git executable from Settings")
    }

    static var chooseGitPanelPrompt: String {
        String(localized: "Choose", comment: "Default button of the panel that chooses the Git executable from Settings")
    }

    static var discardLabel: String {
        String(localized: "Discarding changes:", comment: "Label of the discard confirmation option in Settings")
    }

    static var confirmDiscard: String {
        String(localized: "Ask before discarding changes", comment: "Checkbox in Settings that asks for confirmation before discarding changes to files, hunks, and lines")
    }

    static var confirmDiscardExplanation: String {
        String(
            localized: "Force pushing and aborting a merge, rebase, cherry-pick, or revert always ask first.",
            comment: "Explanation below the discard confirmation checkbox in Settings"
        )
    }

    static var advancedSection: String {
        String(localized: "Advanced", comment: "Heading of the advanced section at the end of the Git pane in Settings")
    }

    static var lineStagingOrderLabel: String {
        String(localized: "Partial line staging:", comment: "Label of the line staging order pop-up button in Settings")
    }

    static var lineStagingOrderExplanation: String {
        String(
            localized: "When you stage, unstage, or discard some of the lines in a change, “Swap Line by Line” replaces each selected line in place, so a row you select side by side swaps sides. “Match git gui” puts all the lines you keep first, then the lines you selected.",
            comment: "Explanation below the line staging order in Settings. The quoted names are the options"
        )
    }

    // MARK: - エージェント（T75。SET-06）

    static var agentPane: String {
        String(localized: "Agent", comment: "Settings pane and the title of the Settings window while the pane is selected")
    }

    static var claudeExecutableLabel: String {
        String(localized: "Claude Code:", comment: "Label of the claude executable in Settings")
    }

    static var locatingClaude: String {
        String(localized: "Looking for Claude Code…", comment: "Shown in the agent panel while it looks for the claude command")
    }

    static var claudeExecutableExplanation: String {
        String(
            localized: "If you don’t choose one, MiketaReviewer uses the first claude on your login shell’s PATH. Claude Code \(ClaudeCodeCompatibility.minimumVersion.description) or later is required.",
            comment: "Explanation below the claude executable in Settings. The argument is the minimum version"
        )
    }

    static var chooseClaudePanelMessage: String {
        String(localized: "Choose the claude executable to use.", comment: "Message of the panel that chooses the claude executable from Settings")
    }

    static var shellEnvironmentLabel: String {
        String(localized: "Environment:", comment: "Label of the shell environment in the Agent pane of Settings")
    }

    static var reloadShellEnvironment: String {
        String(localized: "Reload", comment: "Button in Settings that reads the environment variables from the login shell again")
    }

    static var reloadingShellEnvironment: String {
        String(localized: "Reloading the environment", comment: "Accessibility label of the progress indicator while the environment is read again")
    }

    static var shellEnvironmentExplanation: String {
        String(
            localized: "Claude Code and Git run with the PATH and other variables from your login shell. Reload after you change your shell configuration.",
            comment: "Explanation below the shell environment in Settings"
        )
    }

    static var defaultModeLabel: String {
        String(localized: "Default permission mode:", comment: "Label of the default permission mode pop-up button in Settings")
    }

    static var defaultModeExplanation: String {
        String(
            localized: "New and resumed sessions start in this mode. Modes that skip permission prompts can only be turned on in the agent panel.",
            comment: "Explanation below the default permission mode in Settings"
        )
    }

    static var sendKeyLabel: String {
        String(localized: "Send with:", comment: "Label of the send key pop-up button in Settings")
    }

    static var notificationsLabel: String {
        String(localized: "Notifications:", comment: "Label of the agent notification option in Settings")
    }

    static var notifyAgentEvents: String {
        String(
            localized: "Notify me when a turn ends or the agent asks for permission",
            comment: "Checkbox in Settings that turns agent notifications on or off"
        )
    }

    static var notificationsExplanation: String {
        String(
            localized: "Shown only while MiketaReviewer is in the background, with a badge on the Dock icon. You can change how notifications appear in System Settings.",
            comment: "Explanation below the agent notification checkbox in Settings"
        )
    }
}
