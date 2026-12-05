import AgentKit
import AppKit
import Foundation
@testable import MiketaReviewer
import ProcessKit
import Synchronization
import Testing
import WorkspaceKit

/// 設定のエージェントの項目と送る前の保存（T75。設計書 2.3 の「エージェント」のペイン、7.1。仕様 SET-02、SET-06）
@MainActor
struct AgentSettingsTests {
    // MARK: - 保存と不正な値

    @Test func defaultsWhenNothingIsStored() {
        let settings = AppSettings(userDefaults: EditorTestSupport.makeUserDefaults())
        #expect(settings.autosavesBeforeAgentMessage)
        #expect(settings.autosavePolicy == AutosavePolicy(savesWhenInactive: true, savesBeforeAgentMessage: true))
        #expect(settings.claudeExecutablePath == nil)
        #expect(settings.agentDefaultMode == .default)
        #expect(settings.agentDefaultMode.modeID == AgentModeID(rawValue: "default"))
        #expect(settings.notifiesAgentEvents)
    }

    @Test func valuesRoundTripThroughUserDefaults() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.autosavesBeforeAgentMessage = false
        settings.claudeExecutablePath = URL(filePath: "/bin/sh")
        settings.agentDefaultMode = .acceptEdits
        settings.notifiesAgentEvents = false
        #expect(settings.autosavePolicy.savesBeforeAgentMessage == false)
        #expect(defaults.string(forKey: AppSettings.Key.claudeExecutablePath) == "/bin/sh")
        #expect(defaults.string(forKey: AppSettings.Key.agentDefaultMode) == "acceptEdits")

        let reloaded = AppSettings(userDefaults: defaults)
        #expect(!reloaded.autosavesBeforeAgentMessage)
        #expect(reloaded.claudeExecutablePath == URL(filePath: "/bin/sh"))
        #expect(reloaded.agentDefaultMode == .acceptEdits)
        #expect(!reloaded.notifiesAgentEvents)

        settings.claudeExecutablePath = nil
        #expect(defaults.object(forKey: AppSettings.Key.claudeExecutablePath) == nil)
    }

    /// 知らないモードと、権限確認を省略するモードは既定として読む（計画 3 の Q5）。真偽値でない値は既定
    @Test(arguments: ["bypassPermissions", "auto", "Plan", ""])
    func unknownOrSkippingModesFallBackToTheDefault(stored: String) {
        let defaults = EditorTestSupport.makeUserDefaults { $0.set(stored, forKey: AppSettings.Key.agentDefaultMode) }
        #expect(AppSettings(userDefaults: defaults).agentDefaultMode == .default)
        #expect(!AgentDefaultMode.allCases.map(\.rawValue).contains("bypassPermissions"))
        #expect(!AgentDefaultMode.allCases.map(\.rawValue).contains("auto"))
    }

    @Test func invalidStoredValuesFallBack() {
        let defaults = EditorTestSupport.makeUserDefaults {
            $0.set("yes", forKey: AppSettings.Key.autosavesBeforeAgentMessage)
            $0.set("no", forKey: AppSettings.Key.notifiesAgentEvents)
            $0.set("/no/such/claude-for-miketa", forKey: AppSettings.Key.claudeExecutablePath)
        }
        let settings = AppSettings(userDefaults: defaults)
        #expect(settings.autosavesBeforeAgentMessage)
        #expect(settings.notifiesAgentEvents)
        // 見つからないパスは使わないが、保存した値は消さない（git と同じ）
        #expect(settings.claudeExecutablePath == nil)
        #expect(defaults.string(forKey: AppSettings.Key.claudeExecutablePath) == "/no/such/claude-for-miketa")

        settings.claudeExecutablePath = URL(string: "https://example.com/claude")
        #expect(settings.claudeExecutablePath == nil)
    }

    // MARK: - 文

    nonisolated private static func detection(
        executable: String? = "/opt/homebrew/bin/claude",
        version: [Int]? = [2, 1, 337],
        compatibility: AgentDetection.Compatibility = .verified,
        login: AgentDetection.LoginState = .loggedIn,
        failure: AgentDetection.LocateFailure? = nil
    ) -> AgentDetection {
        AgentDetection(
            provider: .claudeCode, executable: executable.map { URL(filePath: $0) }, source: .path,
            version: version.map(AgentVersion.init), compatibility: compatibility, login: login, locateFailure: failure
        )
    }

    /// パスと版、範囲の判定、使えない理由と対処（対話パネルと同じ文）
    @Test func detectionTexts() {
        let usable = AgentSettingsPresentation.text(for: Self.detection())
        #expect(usable.path == "/opt/homebrew/bin/claude")
        #expect(usable.version?.contains("2.1.337") == true)
        #expect(usable.problem == nil && usable.warning == nil)

        let newer = AgentSettingsPresentation.text(for: Self.detection(
            version: [2, 2, 0], compatibility: .newerThanVerified(verifiedUpTo: AgentVersion([2, 1, 337]))
        ))
        #expect(newer.version != usable.version)
        #expect(newer.warning == AgentStrings.newerThanVerified(installed: "2.2.0", verified: "2.1.337"))
        #expect(newer.problem == nil)

        let old = AgentSettingsPresentation.text(for: Self.detection(
            version: [2, 0, 1], compatibility: .tooOld(minimum: AgentVersion([2, 1, 337]))
        ))
        #expect(old.problem == AgentStrings.tooOldMessage(installed: "2.0.1", minimum: "2.1.337"))

        let loggedOut = AgentSettingsPresentation.text(for: Self.detection(login: .notLoggedIn))
        #expect(loggedOut.problem == AgentStrings.notLoggedInMessage)

        let missing = AgentSettingsPresentation.text(for: Self.detection(executable: nil, version: nil, compatibility: .unknown, login: .unknown))
        #expect(missing.path == nil && missing.version == nil)
        #expect(missing.problem == AgentStrings.notFoundMessage)

        // 手動指定の誤りは、指定したパスを挙げる
        let invalid = AgentSettingsPresentation.text(for: Self.detection(
            executable: nil, version: nil, compatibility: .unknown, login: .unknown,
            failure: .overrideNotRunnable(URL(filePath: "/tmp/claude"))
        ))
        #expect(invalid.problem == AgentStrings.invalidOverrideMessage(path: "/tmp/claude"))
    }

    /// シェル環境の出どころ。失敗したときは理由を含む
    @Test func environmentTexts() {
        #expect(AgentSettingsPresentation.environmentText(.loginShell(URL(filePath: "/bin/zsh"))).contains("/bin/zsh"))
        let reasons: [ShellEnvironmentError] = [.shellNotFound, .timedOut(.seconds(5)), .noResult(.exited(1))]
        for reason in reasons {
            let text = AgentSettingsPresentation.environmentText(.fallback(reason))
            #expect(text.contains(AgentSettingsPresentation.failureReason(reason)))
        }
        #expect(Set(reasons.map(AgentSettingsPresentation.failureReason)).count == reasons.count)
        #expect(AgentSettingsPresentation.failureReason(.timedOut(.seconds(5))).contains("5"))
    }

    /// 送信キーと既定の権限モードの名前はそれぞれ異なる。権限モードの名前は対話パネルと同じ
    @Test func optionTitles() {
        let keys = AgentSendKey.allCases
        #expect(Set(keys.map(AgentSettingsPresentation.sendKeyTitle)).count == keys.count)
        #expect(Set(keys.map(AgentSettingsPresentation.sendKeyExplanation)).count == keys.count)
        let modes = AgentDefaultMode.allCases
        #expect(Set(modes.map(AgentSettingsPresentation.modeTitle)).count == modes.count)
        #expect(AgentSettingsPresentation.modeTitle(.plan) == AgentStrings.modeName("plan", name: nil))
    }

    // MARK: - 解決した claude（AgentExecutableStatus）

    /// 呼ばれた回数を数え、決めた結果を返す
    private final class FakeDetector: Sendable {
        private let state = Mutex<(count: Int, result: AgentDetection)>((0, AgentSettingsTests.detection()))
        var count: Int { state.withLock { $0.count } }

        func setResult(_ result: AgentDetection) {
            state.withLock { $0.result = result }
        }

        var detect: AgentExecutableStatus.Detect {
            {
                self.state.withLock { state in
                    state.count += 1
                    return state.result
                }
            }
        }
    }

    /// 作っただけでは探さない。`refresh()` で探し、手動指定を変えると探し直す
    @Test func detectsWhenAskedAndWhenTheOverrideChanges() async {
        let settings = EditorTestSupport.makeSettings()
        let detector = FakeDetector()
        let status = AgentExecutableStatus(settings: settings, detect: detector.detect, shellEnvironment: nil)
        await Task.yield()
        #expect(detector.count == 0)
        #expect(status.state == .locating)

        status.refresh()
        await status.waitUntilSettled()
        #expect(status.state == .detected(Self.detection()))
        #expect(detector.count == 1)

        let failure = Self.detection(executable: nil, version: nil, compatibility: .unknown, login: .unknown, failure: .overrideNotFound(URL(filePath: "/bin/sh")))
        detector.setResult(failure)
        settings.claudeExecutablePath = URL(filePath: "/bin/sh")
        await yieldUntil { detector.count == 2 }
        await status.waitUntilSettled()
        #expect(status.state == .detected(failure))
    }

    /// 「再取得」はシェル環境を取得し直し、出どころを出し、探し直して、「Git」のペインにも知らせる
    @Test func reloadingTheEnvironmentDetectsAgain() async {
        let settings = EditorTestSupport.makeSettings()
        let detector = FakeDetector()
        let shell = ShellEnvironment(fixed: ProcessEnvironment(["PATH": "/usr/bin"]))
        let status = AgentExecutableStatus(settings: settings, detect: detector.detect, shellEnvironment: shell)
        var reloaded = 0
        status.onEnvironmentReloaded = { reloaded += 1 }

        status.reloadEnvironment()
        #expect(status.isReloadingEnvironment)
        await status.waitUntilSettled()
        #expect(!status.isReloadingEnvironment)
        #expect(status.environment == .fixed)
        #expect(detector.count == 1)
        #expect(reloaded == 1)
    }

    /// `claude` のパスを変えて探し直している最中や、探した結果が使えなくても、動いているターンは止められる
    @Test func runningTurnStaysStoppableWhileRedetecting() {
        let session = AgentAreaSession(reference: AgentSessionReference(provider: .claudeCode, id: "s1"), status: .running)
        let failed = AgentDetection(
            provider: .claudeCode, executable: nil, source: nil, version: nil, compatibility: .unknown, login: .unknown,
            locateFailure: .overrideNotFound(URL(filePath: "/no/claude"))
        )
        for detection in [AgentPanelState.Detection.detecting, .detected(failed)] {
            let state = AgentPanelState(
                hasAgent: true, isTrusted: true, isRepository: true, detection: detection, session: session,
                isStarting: false, isTurnActive: true, isTurnRunning: true, hasConversation: true
            )
            #expect(state.canStop)
            #expect(!state.canSend)
        }
    }

    // MARK: - 通知の設定（AG-11）

    /// 通知を切ると、背面でも通知もバッジも出さない
    @Test func disabledNotificationsPostNothing() async {
        let poster = FakeNotificationPoster()
        var enabled = false
        var badges: [String?] = []
        let center = AgentAttentionCenter(
            poster: poster, isAppActive: { false }, isEnabled: { enabled }, setBadge: { badges.append($0) }
        )
        center.notify(.turnEnded(.endTurn), workspaceID: "ws1", folderName: "Project")
        await center.postingTask?.value
        #expect(poster.posted.isEmpty)
        #expect(badges.isEmpty)

        enabled = true
        center.notify(.turnEnded(.endTurn), workspaceID: "ws1", folderName: "Project")
        await center.postingTask?.value
        #expect(poster.posted.count == 1)
        #expect(badges == ["1"])
    }

    // MARK: - 送る前の未保存の確認（M7）

    /// ウィンドウのシートで、未保存のファイルの名前を渡して尋ねる。ウィンドウがなければ送らない
    @Test func unsavedSendPromptAsksOnTheWindow() async throws {
        let prompter = FakeUnsavedChangesPrompter()
        prompter.sendAnswers = [.saveAndSend]
        let prompt = UnsavedSendPrompt(prompter: prompter)
        #expect(await prompt.ask([WorkspacePath("Sources/a.swift")!]) == .cancel)
        #expect(prompter.events.isEmpty)

        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        prompt.window = window
        #expect(await prompt.ask([WorkspacePath("Sources/a.swift")!, WorkspacePath("b.txt")!]) == .saveAndSend)
        #expect(prompter.events == [.sendWithUnsaved(["a.swift", "b.txt"])])
    }

    /// 確認の体裁: 右から「保存して送信」（既定）、「キャンセル」（Esc）、「保存せずに送信」（⌘D）。1 つならファイル名を題に出す
    @Test func sendWithUnsavedChangesAlert() {
        let single = UnsavedChangesAlert.makeSendWithUnsavedChangesAlert(fileNames: ["a.swift"])
        #expect(single.messageText.contains("a.swift"))
        #expect(single.buttons.map { $0.accessibilityIdentifier() } == [
            UnsavedChangesAlert.ButtonIdentifier.saveAndSend,
            UnsavedChangesAlert.ButtonIdentifier.cancel,
            UnsavedChangesAlert.ButtonIdentifier.sendWithoutSaving,
        ])
        #expect(single.buttons[1].keyEquivalent == "\u{1b}")
        #expect(single.buttons[2].keyEquivalent == "d")
        #expect(single.buttons[2].keyEquivalentModifierMask == .command)

        let several = UnsavedChangesAlert.makeSendWithUnsavedChangesAlert(fileNames: ["a.swift", "b.txt"])
        #expect(several.messageText != single.messageText)
        #expect(several.informativeText.contains("a.swift") && several.informativeText.contains("b.txt"))

        #expect(UnsavedChangesAlert.sendDecision(for: .alertFirstButtonReturn) == .saveAndSend)
        #expect(UnsavedChangesAlert.sendDecision(for: .alertSecondButtonReturn) == .cancel)
        #expect(UnsavedChangesAlert.sendDecision(for: .alertThirdButtonReturn) == .sendWithoutSaving)
    }
}
