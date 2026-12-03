import AppKit
import SwiftUI

/// 設定ウィンドウのペイン（設計書 2.3。仕様 SET-01〜SET-03）。並びがツールバーの並びになる。
///
/// 項目のないペインは置かない。後のフェーズでペインを足すときは、場合を足し、SwiftUI のビューを作って
/// `makeContentView(context:)` に足し、項目を `AppSettings` に足す（差分と Git はフェーズ 2、エージェントはフェーズ 3）。
enum SettingsPane: String, CaseIterable {
    case general
    case editor

    /// ペインの中身の幅（すべてのペインで同じにし、切り替えで高さだけが変わるようにする）
    static let contentWidth: CGFloat = 520

    /// ツールバーの項目名とウィンドウのタイトル
    var title: String {
        switch self {
        case .general: SettingsStrings.generalPane
        case .editor: SettingsStrings.editorPane
        }
    }

    /// ツールバーの項目の画像（SF Symbols）
    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .editor: "pencil"
        }
    }

    /// ペインの中身。幅を揃え、上端に寄せる（ウィンドウの大きさが変わる間に中身が動かない）
    @MainActor
    func makeContentView(context: SettingsPaneContext) -> AnyView {
        let content: AnyView = switch self {
        case .general: AnyView(GeneralSettingsView(settings: context.settings))
        case .editor: AnyView(EditorSettingsView(settings: context.settings, chooseFont: context.chooseFont))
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
}
