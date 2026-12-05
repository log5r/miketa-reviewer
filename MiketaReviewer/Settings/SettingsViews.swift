import AppKit
import DiffCore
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
    static let diffLayout = "settings-diff-layout"
    static let diffContext = "settings-diff-context"
    static let diffContextStepper = "settings-diff-context-stepper"
    static let inlineGranularity = "settings-diff-inline-granularity"
    static let gitStatus = "settings-git-status"
    static let chooseGit = "settings-git-choose"
    static let useDefaultGit = "settings-git-use-default"
    static let confirmDiscard = "settings-git-confirm-discard"
    static let lineStagingOrder = "settings-git-line-staging-order"
    static let autosaveBeforeAgentMessage = "settings-autosave-before-agent-message"
    static let claudeStatus = "settings-agent-claude-status"
    static let chooseClaude = "settings-agent-claude-choose"
    static let useDefaultClaude = "settings-agent-claude-use-default"
    static let shellEnvironment = "settings-agent-shell-environment"
    static let reloadShellEnvironment = "settings-agent-reload-shell-environment"
    static let defaultMode = "settings-agent-default-mode"
    static let sendKey = "settings-agent-send-key"
    static let agentNotifications = "settings-agent-notifications"
}

/// 「一般」のペイン（SET-02）: 外観、自動保存（ED-08。「非アクティブになったとき」と「エージェントへ送る前」（T75。計画 3 の M7））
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
                    Toggle(SettingsStrings.autosaveBeforeAgentMessage, isOn: $settings.autosavesBeforeAgentMessage)
                        .accessibilityIdentifier(SettingsIdentifier.autosaveBeforeAgentMessage)
                        .padding(.top, 6)
                    SettingsExplanation(text: SettingsStrings.autosaveBeforeAgentMessageExplanation)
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

/// 「差分」のペイン（SET-04。T52）: 既定のレイアウト、文脈行数、行内差分の粒度。空白の扱い（DF-08）は P1
struct DiffSettingsView: View {
    @Bindable var settings: AppSettings

    /// 文脈行数の欄の書式。範囲外と数でない入力は受け付けない（欄は元の値に戻る）
    private static let contextFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.allowsFloats = false
        formatter.minimum = NSNumber(value: AppSettings.diffContextLinesRange.lowerBound)
        formatter.maximum = NSNumber(value: AppSettings.diffContextLinesRange.upperBound)
        return formatter
    }()

    var body: some View {
        Form {
            LabeledContent(SettingsStrings.diffLayoutLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Picker(SettingsStrings.diffLayoutLabel, selection: $settings.diffLayout) {
                        ForEach(DiffLayout.allCases, id: \.self) { layout in
                            Text(layout.settingsTitle).tag(layout)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier(SettingsIdentifier.diffLayout)
                    SettingsExplanation(text: SettingsStrings.diffLayoutExplanation)
                }
            }

            LabeledContent(SettingsStrings.diffContextLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        // 名前は accessibilityLabel だけで付ける（タブ幅の欄と同じ）
                        TextField(value: $settings.diffContextLines, formatter: Self.contextFormatter) { EmptyView() }
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 44)
                            .accessibilityLabel(SettingsStrings.diffContextLines)
                            .accessibilityIdentifier(SettingsIdentifier.diffContext)
                        Stepper(value: $settings.diffContextLines, in: AppSettings.diffContextLinesRange) { EmptyView() }
                            .labelsHidden()
                            .accessibilityLabel(SettingsStrings.diffContextLines)
                            .accessibilityIdentifier(SettingsIdentifier.diffContextStepper)
                        Text(SettingsStrings.lines)
                            .accessibilityHidden(true)
                    }
                    SettingsExplanation(text: SettingsStrings.diffContextExplanation)
                }
            }
            .padding(.top, 8)

            LabeledContent(SettingsStrings.inlineGranularityLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Picker(SettingsStrings.inlineGranularityLabel, selection: $settings.inlineDiffGranularity) {
                        ForEach(InlineGranularity.allCases, id: \.self) { granularity in
                            Text(granularity.settingsTitle).tag(granularity)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier(SettingsIdentifier.inlineGranularity)
                    SettingsExplanation(text: SettingsStrings.inlineGranularityExplanation)
                }
            }
            .padding(.top, 8)
        }
        .formStyle(.columns)
    }
}

/// 「Git」のペイン（SET-05、SET-07。T52）: git の実行ファイル、変更の破棄の確認、上級者向けの行単位のステージの並び。
/// git の挙動の設定（pull の方式など）は置かない（SET-07）。自動 fetch の間隔（GIT-23）は P1
struct GitSettingsView: View {
    @Bindable var settings: AppSettings
    let status: GitExecutableStatus
    /// 「選択…」。git の実行ファイルを選ぶパネルを出す
    let chooseGit: () -> Void

    var body: some View {
        Form {
            LabeledContent(SettingsStrings.gitExecutableLabel) {
                VStack(alignment: .leading, spacing: 6) {
                    GitStatusText(state: status.state)
                    HStack(spacing: 8) {
                        Button(SettingsStrings.chooseGit, action: chooseGit)
                            .accessibilityIdentifier(SettingsIdentifier.chooseGit)
                        Button(SettingsStrings.useDefaultGit) {
                            settings.gitExecutablePath = nil
                        }
                        .disabled(settings.gitExecutablePath == nil)
                        .accessibilityIdentifier(SettingsIdentifier.useDefaultGit)
                    }
                    SettingsExplanation(text: SettingsStrings.gitExecutableExplanation)
                }
            }
            .onAppear { status.refresh() }

            LabeledContent(SettingsStrings.discardLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(SettingsStrings.confirmDiscard, isOn: $settings.confirmsDiscardingChanges)
                        .accessibilityIdentifier(SettingsIdentifier.confirmDiscard)
                    SettingsExplanation(text: SettingsStrings.confirmDiscardExplanation)
                }
            }
            .padding(.top, 8)

            Section {
                LabeledContent(SettingsStrings.lineStagingOrderLabel) {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker(SettingsStrings.lineStagingOrderLabel, selection: $settings.lineStagingOrder) {
                            ForEach(IndexEdit.LineOrder.allCases, id: \.self) { order in
                                Text(order.settingsTitle).tag(order)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityIdentifier(SettingsIdentifier.lineStagingOrder)
                        SettingsExplanation(text: SettingsStrings.lineStagingOrderExplanation)
                    }
                }
            } header: {
                Text(SettingsStrings.advancedSection)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 16)
            }
        }
        .formStyle(.columns)
    }
}

/// 解決した git のパスと版、または使えない理由。選択でき、読み上げは 1 つの要素にする
private struct GitStatusText: View {
    let state: GitExecutableStatus.State

    var body: some View {
        Group {
            switch state {
            case .locating:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(SettingsStrings.locatingGit)
                        .foregroundStyle(.secondary)
                }
            case .found(let path, let version):
                VStack(alignment: .leading, spacing: 2) {
                    Text(path)
                    if !version.isEmpty {
                        Text(version)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
            case .failed(let reason):
                Label {
                    Text(reason)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: 320, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(SettingsIdentifier.gitStatus)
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

/// 「エージェント」のペイン（SET-06。T75）: Claude Code の実行ファイル、シェル環境、既定の権限モード、送信キー、通知。
/// 既定のプロバイダはフェーズ 4（Codex）で足す
struct AgentSettingsView: View {
    @Bindable var settings: AppSettings
    let status: AgentExecutableStatus
    /// 「選択…」。`claude` の実行ファイルを選ぶパネルを出す
    let chooseClaude: () -> Void

    var body: some View {
        Form {
            LabeledContent(SettingsStrings.claudeExecutableLabel) {
                VStack(alignment: .leading, spacing: 6) {
                    AgentDetectionText(state: status.state)
                    HStack(spacing: 8) {
                        Button(SettingsStrings.chooseGit, action: chooseClaude)
                            .accessibilityIdentifier(SettingsIdentifier.chooseClaude)
                        Button(SettingsStrings.useDefaultGit) {
                            settings.claudeExecutablePath = nil
                        }
                        .disabled(settings.claudeExecutablePath == nil)
                        .accessibilityIdentifier(SettingsIdentifier.useDefaultClaude)
                    }
                    SettingsExplanation(text: SettingsStrings.claudeExecutableExplanation)
                }
            }
            .onAppear { status.refresh() }

            LabeledContent(SettingsStrings.shellEnvironmentLabel) {
                VStack(alignment: .leading, spacing: 6) {
                    if let environment = status.environment {
                        Text(AgentSettingsPresentation.environmentText(environment))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 320, alignment: .leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier(SettingsIdentifier.shellEnvironment)
                    }
                    HStack(spacing: 8) {
                        Button(SettingsStrings.reloadShellEnvironment) {
                            status.reloadEnvironment()
                        }
                        .disabled(status.isReloadingEnvironment || status.state == .unavailable)
                        .accessibilityIdentifier(SettingsIdentifier.reloadShellEnvironment)
                        if status.isReloadingEnvironment {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel(SettingsStrings.reloadingShellEnvironment)
                        }
                    }
                    SettingsExplanation(text: SettingsStrings.shellEnvironmentExplanation)
                }
            }
            .padding(.top, 8)

            LabeledContent(SettingsStrings.defaultModeLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Picker(SettingsStrings.defaultModeLabel, selection: $settings.agentDefaultMode) {
                        ForEach(AgentDefaultMode.allCases, id: \.self) { mode in
                            Text(AgentSettingsPresentation.modeTitle(mode)).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier(SettingsIdentifier.defaultMode)
                    SettingsExplanation(text: SettingsStrings.defaultModeExplanation)
                }
            }
            .padding(.top, 8)

            LabeledContent(SettingsStrings.sendKeyLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Picker(SettingsStrings.sendKeyLabel, selection: $settings.agentSendKey) {
                        ForEach(AgentSendKey.allCases, id: \.self) { key in
                            Text(AgentSettingsPresentation.sendKeyTitle(key)).tag(key)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier(SettingsIdentifier.sendKey)
                    SettingsExplanation(text: AgentSettingsPresentation.sendKeyExplanation(settings.agentSendKey))
                }
            }
            .padding(.top, 8)

            LabeledContent(SettingsStrings.notificationsLabel) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(SettingsStrings.notifyAgentEvents, isOn: $settings.notifiesAgentEvents)
                        .accessibilityIdentifier(SettingsIdentifier.agentNotifications)
                    SettingsExplanation(text: SettingsStrings.notificationsExplanation)
                }
            }
            .padding(.top, 8)
        }
        .formStyle(.columns)
    }
}

/// 解決した `claude` のパス、版、使えない理由。選択でき、読み上げは 1 つの要素にする
private struct AgentDetectionText: View {
    let state: AgentExecutableStatus.State

    var body: some View {
        Group {
            switch state {
            case .locating:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(SettingsStrings.locatingClaude)
                        .foregroundStyle(.secondary)
                }
            case .unavailable:
                Text(AgentStrings.unavailableMessage)
                    .foregroundStyle(.secondary)
            case .detected(let detection):
                let text = AgentSettingsPresentation.text(for: detection)
                VStack(alignment: .leading, spacing: 2) {
                    if let path = text.path {
                        Text(path)
                    }
                    if let version = text.version {
                        Text(version)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let message = text.problem ?? text.warning {
                        Label {
                            Text(message)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.yellow)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .textSelection(.enabled)
            }
        }
        .frame(maxWidth: 320, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(SettingsIdentifier.claudeStatus)
    }
}
