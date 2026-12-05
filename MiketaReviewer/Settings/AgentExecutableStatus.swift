import AgentKit
import Foundation
import Observation
import ProcessKit

/// 設定の「エージェント」のペインに出す、CLI の検出の結果とシェル環境の出どころ（T75。設計書 2.3。仕様 SET-06、AG-14）。
///
/// `AppSettings.claudeExecutablePath` を購読し、変わるたびに探し直す。最初に探すのは「エージェント」のペインが出たとき
/// （設定ウィンドウを開いただけでは `claude` を実行しない）。探している途中で探し直すときは前の Task を止め、最後に始めた結果だけを当てる
/// （`GitExecutableStatus` と同じ）。
@MainActor
@Observable
final class AgentExecutableStatus {
    enum State: Equatable {
        case locating
        /// パス、版、範囲の判定、ログイン、手動指定の誤り
        case detected(AgentDetection)
        /// エージェントを使わない起動（ユニットテストのホスト）
        case unavailable
    }

    /// 設定の手動指定を読んで探し、版とログインを調べる
    typealias Detect = @Sendable () async -> AgentDetection

    private(set) var state: State
    /// 最後に取得したシェル環境の出どころ。まだ取得していなければ nil
    private(set) var environment: ResolvedShellEnvironment.Source?
    /// シェル環境を取得し直している
    private(set) var isReloadingEnvironment = false
    /// シェル環境を取得し直した（「Git」のペインの表示も探し直す。`AppDelegate` が設定する）
    @ObservationIgnored var onEnvironmentReloaded: (() -> Void)?

    @ObservationIgnored private let detect: Detect?
    @ObservationIgnored private let shellEnvironment: ShellEnvironment?
    @ObservationIgnored private var detectTask: Task<Void, Never>?
    @ObservationIgnored private var environmentTask: Task<Void, Never>?
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// 今の結果を探したときの手動指定。同じ指定で探し直す間は、前の結果を出したままにする（ちらつかない）
    @ObservationIgnored private var shownOverride: URL??

    /// - Parameters:
    ///   - detect: nil なら「使えない」を出し、探さない
    ///   - shellEnvironment: nil なら出どころを出さず、再取得もしない
    init(settings: AppSettings, detect: Detect?, shellEnvironment: ShellEnvironment?) {
        self.detect = detect
        self.shellEnvironment = shellEnvironment
        state = detect == nil ? .unavailable : .locating
        environment = shellEnvironment?.latest?.source
        guard detect != nil else { return }
        observationTask = Task { [weak self] in
            var isFirst = true
            for await override in Observations({ settings.claudeExecutablePath }) {
                guard let self else { return }
                if isFirst {
                    isFirst = false
                    continue
                }
                self.refresh(override: override)
            }
        }
        currentOverride = { settings.claudeExecutablePath }
    }

    @ObservationIgnored private var currentOverride: () -> URL? = { nil }

    isolated deinit {
        observationTask?.cancel()
        detectTask?.cancel()
        environmentTask?.cancel()
    }

    /// 探し直す（ペインが出たとき）。シェル環境の出どころも読み直す
    func refresh() {
        refresh(override: currentOverride())
    }

    private func refresh(override: URL?) {
        environment = shellEnvironment?.latest?.source ?? environment
        guard let detect else { return }
        detectTask?.cancel()
        generation += 1
        let generation = generation
        if shownOverride != .some(override) {
            state = .locating
        }
        detectTask = Task { [weak self] in
            let detection = await detect()
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            self.state = .detected(detection)
            self.shownOverride = .some(override)
            self.environment = self.shellEnvironment?.latest?.source ?? self.environment
            self.detectTask = nil
        }
    }

    /// ログインシェルから環境を取得し直し、探し直す（SET-06。設計書 4.2）
    func reloadEnvironment() {
        guard let shellEnvironment, !isReloadingEnvironment else { return }
        isReloadingEnvironment = true
        environmentTask = Task { [weak self] in
            let resolved = try? await shellEnvironment.refresh()
            guard let self else { return }
            self.isReloadingEnvironment = false
            self.environmentTask = nil
            if let resolved {
                self.environment = resolved.source
            }
            // 同じ手動指定でも、PATH が変わると見つかる CLI が変わるので、出したまま探し直す
            self.refresh()
            self.onEnvironmentReloaded?()
        }
    }

    /// 探している最中と取得し直している最中の処理が終わるまで待つ（テスト）
    func waitUntilSettled() async {
        while true {
            if let task = environmentTask {
                await task.value
                continue
            }
            if let task = detectTask {
                await task.value
                if detectTask == task { return }
                continue
            }
            return
        }
    }
}

/// 「エージェント」のペインの文（T75。純粋な関数。テストする）
enum AgentSettingsPresentation {
    /// 検出の結果の表示
    struct DetectionText: Equatable {
        /// 見つけたパス
        var path: String?
        /// 版と範囲の判定（「2.1.337 — 対応しています」など）
        var version: String?
        /// 使えない理由と対処。使えるなら nil
        var problem: String?
        /// 使えるが注意すること（検証済みの範囲より新しい）
        var warning: String?
    }

    static func text(for detection: AgentDetection) -> DetectionText {
        var text = DetectionText(path: detection.executable?.path(percentEncoded: false))
        if let version = detection.version {
            text.version = if detection.compatibility == .verified {
                String(localized: "Version \(version.description) (supported)", comment: "Claude Code version in Settings when it is in the tested range. The argument is the version")
            } else {
                String(localized: "Version \(version.description)", comment: "Claude Code version in Settings. The argument is the version")
            }
        }
        if case .newerThanVerified(let verified) = detection.compatibility, let version = detection.version {
            text.warning = AgentStrings.newerThanVerified(installed: version.description, verified: verified.description)
        }
        text.problem = detection.problem.map(problemText)
        return text
    }

    /// 使えない理由と対処（対話パネルの知らせと同じ文）
    static func problemText(_ problem: AgentDetection.Problem) -> String {
        switch problem {
        case .invalidOverride(.overrideNotFound(let url)), .invalidOverride(.overrideNotRunnable(let url)):
            AgentStrings.invalidOverrideMessage(path: url.path(percentEncoded: false))
        case .invalidOverride(.failed):
            AgentStrings.notFoundMessage
        case .notFound:
            AgentStrings.notFoundMessage
        case .versionUnknown:
            AgentStrings.versionUnknownMessage
        case .tooOld(let installed, let minimum):
            AgentStrings.tooOldMessage(installed: installed.description, minimum: minimum.description)
        case .notLoggedIn:
            AgentStrings.notLoggedInMessage
        }
    }

    /// シェル環境の出どころの文。失敗したときは理由と、退避した環境を使っていること
    static func environmentText(_ source: ResolvedShellEnvironment.Source) -> String {
        switch source {
        case .loginShell(let shell):
            String(
                localized: "Loaded from your login shell (\(shell.path(percentEncoded: false))).",
                comment: "Shown in Settings when the environment was read from the login shell. The argument is the shell's path"
            )
        case .fixed:
            String(localized: "Using a fixed environment.", comment: "Shown in Settings when the app runs with a fixed environment (tests)")
        case .fallback(let error):
            String(
                localized: "Couldn’t load the environment from your login shell: \(failureReason(error)) MiketaReviewer is using a default PATH instead.",
                comment: "Shown in Settings when the environment couldn't be read from the login shell. The argument is the reason, a sentence"
            )
        }
    }

    static func failureReason(_ error: ShellEnvironmentError) -> String {
        switch error {
        case .shellNotFound:
            String(localized: "Your login shell wasn’t found.", comment: "Reason the environment couldn't be read from the login shell")
        case .launchFailed:
            String(localized: "Your login shell couldn’t be started.", comment: "Reason the environment couldn't be read from the login shell")
        case .timedOut(let duration):
            String(
                localized: "Your login shell didn’t finish within \(Int(duration.components.seconds)) seconds.",
                comment: "Reason the environment couldn't be read from the login shell. The argument is a number of seconds"
            )
        case .noResult:
            String(localized: "Your login shell didn’t report its environment.", comment: "Reason the environment couldn't be read from the login shell")
        }
    }

    /// 既定の権限モードの名前（対話パネルと同じ）
    static func modeTitle(_ mode: AgentDefaultMode) -> String {
        AgentStrings.modeName(mode.modeID, name: nil)
    }

    /// 送信キーの項目の名前
    static func sendKeyTitle(_ key: AgentSendKey) -> String {
        switch key {
        case .return: String(localized: "Return", comment: "Send key option in Settings: Return sends the message")
        case .commandReturn: String(localized: "Command-Return", comment: "Send key option in Settings: Command-Return sends the message")
        }
    }

    /// 送信キーの説明（改行するキー）
    static func sendKeyExplanation(_ key: AgentSendKey) -> String {
        switch key {
        case .return:
            String(
                localized: "Return and Command-Return send the message. Shift-Return and Option-Return start a new line.",
                comment: "Explanation of the Return send key in Settings"
            )
        case .commandReturn:
            String(
                localized: "Command-Return sends the message. Return and Shift-Return start a new line.",
                comment: "Explanation of the Command-Return send key in Settings"
            )
        }
    }
}
