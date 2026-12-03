import AppKit
import Observation
import WorkspaceKit

/// アプリの設定（設計書 2.2、7.1。仕様 SET-02、SET-03、ED-08）。`AppServices` が 1 つだけ持つ。
///
/// 値は `AppServices.userDefaults` に保存する（`UserDefaults.standard` を直接使わない）。読み込むときと
/// 書き込むときに不正な値を直す。`@Observable` なので、変更は開いているエディタに即時に伝わる（設計書 2.4。
/// エディタは `Observations` で購読する）。
///
/// 項目を足すときは、`Key` に保存先のキーと既定値を、このクラスに `didSet` で保存するプロパティを、
/// `init` に読み込みの 1 行を足す。設定ウィンドウ（T21）はこのクラスのプロパティを直接読み書きする。
@MainActor
@Observable
final class AppSettings {
    /// 保存先のキー。名前を変えると以前の値が読めなくなるので変えない
    enum Key {
        static let editorFontName = "EditorFontName"
        static let editorFontSize = "EditorFontSize"
        static let editorTabWidth = "EditorTabWidth"
        static let editorWrapsLines = "EditorWrapsLines"
        static let autosavesWhenInactive = "AutosaveWhenInactive"
    }

    // MARK: - エディタ（SET-03）

    /// エディタのフォント
    var editorFont: EditorFont {
        didSet {
            let sanitized = editorFont.sanitized
            guard sanitized == editorFont else {
                editorFont = sanitized
                return
            }
            if let name = editorFont.name {
                defaults.set(name, forKey: Key.editorFontName)
            } else {
                defaults.removeObject(forKey: Key.editorFontName)
            }
            defaults.set(Double(editorFont.size), forKey: Key.editorFontSize)
        }
    }

    /// タブ幅（スペースの数）。タブ文字の表示幅と、スペースでインデントする文書で幅が判定できないときの
    /// インデントの幅に使う
    var tabWidth: Int {
        didSet {
            let sanitized = Self.sanitizedTabWidth(tabWidth)
            guard sanitized == tabWidth else {
                tabWidth = sanitized
                return
            }
            defaults.set(tabWidth, forKey: Key.editorTabWidth)
        }
    }

    /// 行を折り返すか（エディタを開いたときの状態）
    var wrapsLines: Bool {
        didSet { defaults.set(wrapsLines, forKey: Key.editorWrapsLines) }
    }

    // MARK: - 保存（ED-08、仕様 7.11）

    /// アプリが非アクティブになったとき、ワークスペースのウィンドウがメインウィンドウでなくなったときに保存するか（T13）
    var autosavesWhenInactive: Bool {
        didSet { defaults.set(autosavesWhenInactive, forKey: Key.autosavesWhenInactive) }
    }

    /// 自動保存の方針（`OpenDocuments.autosave(on:policy:)` に渡す）
    var autosavePolicy: AutosavePolicy {
        AutosavePolicy(savesWhenInactive: autosavesWhenInactive)
    }

    // MARK: - 既定値と範囲

    static let defaultTabWidth = 4
    static let tabWidthRange = 1...16
    static let defaultWrapsLines = true
    static let defaultAutosavesWhenInactive = AutosavePolicy.default.savesWhenInactive

    @ObservationIgnored private let defaults: UserDefaults

    init(userDefaults: UserDefaults) {
        defaults = userDefaults
        editorFont = EditorFont(
            name: userDefaults.string(forKey: Key.editorFontName),
            size: (userDefaults.object(forKey: Key.editorFontSize) as? NSNumber).map { CGFloat($0.doubleValue) }
                ?? EditorFont.defaultSize
        ).sanitized
        tabWidth = Self.sanitizedTabWidth(
            (userDefaults.object(forKey: Key.editorTabWidth) as? NSNumber)?.intValue ?? Self.defaultTabWidth
        )
        wrapsLines = (userDefaults.object(forKey: Key.editorWrapsLines) as? NSNumber)?.boolValue
            ?? Self.defaultWrapsLines
        autosavesWhenInactive = (userDefaults.object(forKey: Key.autosavesWhenInactive) as? NSNumber)?.boolValue
            ?? Self.defaultAutosavesWhenInactive
    }

    /// 範囲外のタブ幅を範囲に収める
    static func sanitizedTabWidth(_ width: Int) -> Int {
        min(max(width, tabWidthRange.lowerBound), tabWidthRange.upperBound)
    }

    /// エディタが使う値の写し。`Observations` で変化を受け取るのに使う
    var editorSnapshot: EditorSettingsSnapshot {
        EditorSettingsSnapshot(font: editorFont, tabWidth: tabWidth, wrapsLines: wrapsLines)
    }
}

/// エディタのフォントの設定。名前が nil ならシステムの等幅フォント。
nonisolated struct EditorFont: Sendable, Hashable {
    /// PostScript 名。nil ならシステムの等幅フォント（SF Mono）
    var name: String?
    /// ポイント数
    var size: CGFloat

    static let defaultSize = NSFont.systemFontSize
    static let sizeRange: ClosedRange<CGFloat> = 6...72
    static let `default` = EditorFont(name: nil, size: defaultSize)

    /// 大きさを範囲に収め、空の名前を nil にした値
    var sanitized: EditorFont {
        let validSize = size.isFinite ? min(max(size, Self.sizeRange.lowerBound), Self.sizeRange.upperBound) : Self.defaultSize
        let validName = name.flatMap { $0.isEmpty ? nil : $0 }
        return EditorFont(name: validName, size: validSize)
    }

    /// 実際に使うフォント。名前のフォントが見つからなければシステムの等幅フォント
    func resolved() -> NSFont {
        if let name, let font = NSFont(name: name, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// エディタが使う設定の値の写し（`Sendable`）
nonisolated struct EditorSettingsSnapshot: Sendable, Hashable {
    var font: EditorFont
    var tabWidth: Int
    var wrapsLines: Bool
}
