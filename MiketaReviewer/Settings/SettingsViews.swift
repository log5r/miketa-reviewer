import AppKit
import SwiftUI

/// UI テストで使う識別子（NFR-09。設計書 2.3）
enum SettingsIdentifier {
    static let appearance = "settings-appearance"
    static let autosaveWhenInactive = "settings-autosave-when-inactive"
    static let font = "settings-font"
    static let changeFont = "settings-change-font"
    static let useDefaultFont = "settings-use-default-font"
    static let tabWidth = "settings-tab-width"
    static let tabWidthStepper = "settings-tab-width-stepper"
    static let wrapLines = "settings-wrap-lines"
}

/// 「一般」のペイン（SET-02）: 外観、自動保存（ED-08。計画 8.3 の G42 の暫定で「非アクティブになったとき」の 1 項目）
struct GeneralSettingsView: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Picker(SettingsStrings.appearanceLabel, selection: $settings.appearance) {
                ForEach(AppAppearance.allCases, id: \.self) { appearance in
                    Text(appearance.title).tag(appearance)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityIdentifier(SettingsIdentifier.appearance)

            LabeledContent(SettingsStrings.autosaveLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(SettingsStrings.autosaveWhenInactive, isOn: $settings.autosavesWhenInactive)
                        .accessibilityIdentifier(SettingsIdentifier.autosaveWhenInactive)
                    SettingsExplanation(text: SettingsStrings.autosaveExplanation)
                }
            }
            .padding(.top, 8)
        }
        .formStyle(.columns)
    }
}

/// 「エディタ」のペイン（SET-03）: フォント、タブ幅、折り返し。不可視文字はフェーズ 4
struct EditorSettingsView: View {
    @Bindable var settings: AppSettings
    /// 「変更…」。標準のフォントパネルを出す（設計書 2.3）
    let chooseFont: () -> Void

    /// タブ幅の欄の書式。範囲外と数でない入力は受け付けない（欄は元の値に戻る）
    private static let tabWidthFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.allowsFloats = false
        formatter.minimum = NSNumber(value: AppSettings.tabWidthRange.lowerBound)
        formatter.maximum = NSNumber(value: AppSettings.tabWidthRange.upperBound)
        return formatter
    }()

    var body: some View {
        Form {
            LabeledContent(SettingsStrings.fontLabel) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(settings.editorFont.displayText)
                        .accessibilityIdentifier(SettingsIdentifier.font)
                    HStack(spacing: 8) {
                        Button(SettingsStrings.changeFont, action: chooseFont)
                            .accessibilityIdentifier(SettingsIdentifier.changeFont)
                        Button(SettingsStrings.useDefaultFont) {
                            settings.editorFont = .default
                        }
                        .disabled(settings.editorFont == .default)
                        .accessibilityIdentifier(SettingsIdentifier.useDefaultFont)
                    }
                }
            }

            LabeledContent(SettingsStrings.tabWidthLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        // 名前は accessibilityLabel だけで付ける（題も付けると VoiceOver が「タブ幅、タブ幅」と 2 度読む）
                        TextField(value: $settings.tabWidth, formatter: Self.tabWidthFormatter) { EmptyView() }
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 44)
                            .accessibilityLabel(SettingsStrings.tabWidth)
                            .accessibilityIdentifier(SettingsIdentifier.tabWidth)
                        Stepper(value: $settings.tabWidth, in: AppSettings.tabWidthRange) { EmptyView() }
                            .labelsHidden()
                            .accessibilityLabel(SettingsStrings.tabWidth)
                            .accessibilityIdentifier(SettingsIdentifier.tabWidthStepper)
                        Text(SettingsStrings.spaces)
                            .accessibilityHidden(true)
                    }
                    SettingsExplanation(text: SettingsStrings.tabWidthExplanation)
                }
            }
            .padding(.top, 8)

            LabeledContent(SettingsStrings.lineWrappingLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(SettingsStrings.wrapLines, isOn: $settings.wrapsLines)
                        .accessibilityIdentifier(SettingsIdentifier.wrapLines)
                    SettingsExplanation(text: SettingsStrings.wrapLinesExplanation)
                }
            }
            .padding(.top, 8)
        }
        .formStyle(.columns)
    }
}

/// 項目の下の説明（小さい文字、二次的な色）
private struct SettingsExplanation: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320, alignment: .leading)
    }
}
