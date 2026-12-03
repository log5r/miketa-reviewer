import AppKit
import Foundation
@testable import MiketaReviewer
import ProcessKit
import Testing
import WorkspaceKit

/// 設定のモデル（設計書 2.2、7.1。仕様 SET-03）。
@MainActor
struct AppSettingsTests {
    @Test func defaultsWhenNothingIsStored() {
        let settings = EditorTestSupport.makeSettings()
        #expect(settings.editorFont == .default)
        #expect(settings.editorFont.name == nil)
        #expect(settings.editorFont.size == NSFont.systemFontSize)
        #expect(settings.tabWidth == 4)
        #expect(settings.wrapsLines == true)
    }

    @Test func valuesRoundTripThroughUserDefaults() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.editorFont = EditorFont(name: "Menlo-Regular", size: 15)
        settings.tabWidth = 2
        settings.wrapsLines = false

        let reloaded = AppSettings(userDefaults: defaults)
        #expect(reloaded.editorFont == EditorFont(name: "Menlo-Regular", size: 15))
        #expect(reloaded.tabWidth == 2)
        #expect(reloaded.wrapsLines == false)

        settings.editorFont = .default
        #expect(defaults.object(forKey: AppSettings.Key.editorFontName) == nil)
        #expect(AppSettings(userDefaults: defaults).editorFont == .default)
    }

    @Test(arguments: [(0, 1), (-3, 1), (17, 16), (100, 16), (8, 8)])
    func tabWidthIsClampedWhenSet(input: Int, expected: Int) {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.tabWidth = input
        #expect(settings.tabWidth == expected)
        #expect(defaults.integer(forKey: AppSettings.Key.editorTabWidth) == expected)
    }

    @Test func invalidStoredValuesAreCorrectedWhenLoaded() {
        let settings = EditorTestSupport.makeSettings { defaults in
            defaults.set(0, forKey: AppSettings.Key.editorTabWidth)
            defaults.set(1000.0, forKey: AppSettings.Key.editorFontSize)
            defaults.set("", forKey: AppSettings.Key.editorFontName)
            defaults.set("not a bool", forKey: AppSettings.Key.editorWrapsLines)
        }
        #expect(settings.tabWidth == 1)
        #expect(settings.editorFont == EditorFont(name: nil, size: 72))
        #expect(settings.wrapsLines == AppSettings.defaultWrapsLines)
    }

    /// 非アクティブ時の自動保存は既定でオン（仕様 7.11）。保存して読み直せ、方針に写る（T13: ED-08）
    @Test func autosaveSettingDefaultsToOnAndRoundTrips() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        #expect(settings.autosavesWhenInactive)
        #expect(settings.autosavePolicy == .default)

        settings.autosavesWhenInactive = false

        #expect(settings.autosavePolicy == AutosavePolicy(savesWhenInactive: false))
        #expect(defaults.object(forKey: AppSettings.Key.autosavesWhenInactive) as? Bool == false)
        #expect(AppSettings(userDefaults: defaults).autosavesWhenInactive == false)
    }

    @Test func invalidStoredAutosaveValueFallsBackToTheDefault() {
        let settings = EditorTestSupport.makeSettings { defaults in
            defaults.set("not a bool", forKey: AppSettings.Key.autosavesWhenInactive)
        }
        #expect(settings.autosavesWhenInactive == AppSettings.defaultAutosavesWhenInactive)
    }

    /// 外観は既定でシステムに従い、保存して読み直せる（T21: SET-02）
    @Test func appearanceDefaultsToSystemAndRoundTrips() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        #expect(settings.appearance == .system)

        settings.appearance = .dark
        #expect(defaults.string(forKey: AppSettings.Key.appearance) == "dark")
        #expect(AppSettings(userDefaults: defaults).appearance == .dark)
        settings.appearance = .light
        #expect(AppSettings(userDefaults: defaults).appearance == .light)
        #expect(AppAppearance.system.appearanceName == nil)
        #expect(AppAppearance.light.appearanceName == .aqua)
        #expect(AppAppearance.dark.appearanceName == .darkAqua)
    }

    @Test(arguments: ["sepia", "", "Dark"])
    func unknownStoredAppearanceFallsBackToSystem(stored: String) {
        let settings = EditorTestSupport.makeSettings { $0.set(stored, forKey: AppSettings.Key.appearance) }
        #expect(settings.appearance == .system)
    }

    @Test func nonStringStoredAppearanceFallsBackToSystem() {
        let settings = EditorTestSupport.makeSettings { $0.set(3, forKey: AppSettings.Key.appearance) }
        #expect(settings.appearance == .system)
    }

    /// この Mac にないフォントとシステムのフォントの名前（`.` で始まる）は、システムの等幅フォントにする（T21: SET-03）。
    /// 読み込みでは保存した名前を消さない（フォントが戻れば次の起動で使う）
    @Test func unusableStoredFontNamesFallBackToTheSystemFont() {
        let defaults = EditorTestSupport.makeUserDefaults { defaults in
            defaults.set("No Such Font For MiketaReviewer", forKey: AppSettings.Key.editorFontName)
            defaults.set(15.0, forKey: AppSettings.Key.editorFontSize)
        }
        let settings = AppSettings(userDefaults: defaults)
        #expect(settings.editorFont == EditorFont(name: nil, size: 15))
        #expect(defaults.string(forKey: AppSettings.Key.editorFontName) == "No Such Font For MiketaReviewer")

        let system = EditorTestSupport.makeSettings { defaults in
            defaults.set(".AppleSystemUIFontMonospaced-Regular", forKey: AppSettings.Key.editorFontName)
        }
        #expect(system.editorFont.name == nil)
    }

    @Test func unusableFontNamesAreNotStoredWhenSet() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.editorFont = EditorFont(name: "No Such Font For MiketaReviewer", size: 14)
        #expect(settings.editorFont == EditorFont(name: nil, size: 14))
        #expect(defaults.object(forKey: AppSettings.Key.editorFontName) == nil)
        settings.editorFont = EditorFont(name: ".AppleSystemUIFontMonospaced-Regular", size: 14)
        #expect(settings.editorFont.name == nil)
    }

    /// フォントパネルで選んだフォントから作る値（設計書 2.3）
    @Test func fontChosenInThePanel() throws {
        #expect(EditorFont(chosen: try #require(NSFont(name: "Menlo-Bold", size: 13))) == EditorFont(name: "Menlo-Bold", size: 13))
        #expect(EditorFont(chosen: .monospacedSystemFont(ofSize: 16, weight: .regular)) == EditorFont(name: nil, size: 16))
        #expect(EditorFont(chosen: .systemFont(ofSize: 2)) == EditorFont(name: nil, size: EditorFont.sizeRange.lowerBound))
    }

    @Test func fontSizeIsClampedWhenSet() {
        let settings = EditorTestSupport.makeSettings()
        settings.editorFont = EditorFont(name: nil, size: 1)
        #expect(settings.editorFont.size == 6)
        settings.editorFont = EditorFont(name: nil, size: .nan)
        #expect(settings.editorFont.size == EditorFont.defaultSize)
    }

    @Test func unknownFontFallsBackToTheSystemMonospacedFont() {
        let font = EditorFont(name: "No Such Font For MiketaReviewer", size: 14).resolved()
        let system = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        #expect(font.fontName == system.fontName)
        #expect(font.pointSize == 14)
        #expect(EditorFont(name: "Menlo-Regular", size: 11).resolved().fontName == "Menlo-Regular")
    }

    /// 設定は `AppServices` の UserDefaults に保存される（`UserDefaults.standard` を使わない）
    @Test func appServicesSettingsUseItsUserDefaults() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let services = AppServices(
            userDefaults: defaults,
            shellEnvironment: ShellEnvironment(fixed: ProcessEnvironment()),
            stateStorage: StateStorage(rootURL: FileManager.default.temporaryDirectory
                .appending(path: "AppSettingsTests-\(UUID().uuidString)", directoryHint: .isDirectory))
        )
        services.settings.tabWidth = 3
        #expect(defaults.integer(forKey: AppSettings.Key.editorTabWidth) == 3)
    }
}
