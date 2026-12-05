import Foundation
import GitCLI
import Observation
import os
import ProcessKit

/// 設定の「Git」のペインに出す、解決した git（T52。設計書 2.3。仕様 SET-05）。
///
/// `AppSettings.gitExecutablePath` を購読し、変わるたびに探し直す。最初に探すのは「Git」のペインが出たとき。結果は表示だけに使い、ワークスペースの git の実行には
/// 渡さない（ホストは開くたびに探す。設計書 3.5）。探している途中で探し直すときは前の Task を止め、最後に始めた結果だけを当てる。
@MainActor
@Observable
final class GitExecutableStatus {
    /// 探した結果
    enum State: Equatable {
        /// 探している
        case locating
        /// 見つけた git のパスと `--version` の行
        case found(path: String, version: String)
        /// 使えない理由の文
        case failed(String)
    }

    /// 見つけた git
    struct Located: Sendable, Equatable {
        var url: URL
        /// `--version` の行
        var version: String?
    }

    /// 手動指定（nil なら探す）から git を探して版を確かめる
    typealias Locate = @Sendable (_ override: URL?) async throws -> Located

    private(set) var state: State = .locating

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let locate: Locate
    @ObservationIgnored private var locateTask: Task<Void, Never>?
    @ObservationIgnored private var observationTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// 今の結果を探したときの手動指定。同じ指定で探し直す間は、前の結果を出したままにする（ペインを出すたびにちらつかない）
    @ObservationIgnored private var shownOverride: URL??

    private static let logger = Logger(subsystem: AppLog.subsystem, category: "Settings.git")

    init(settings: AppSettings, locate: @escaping Locate) {
        self.settings = settings
        self.locate = locate
        // 最初に探すのは、ペインが出たとき（`refresh()`）。設定ウィンドウを開いただけでは git を実行しない。
        // 購読は最初の値も受けるので、それは飛ばす
        observationTask = Task { [weak self] in
            var isFirst = true
            for await _ in Observations({ settings.gitExecutablePath }) {
                guard let self else { return }
                if isFirst {
                    isFirst = false
                    continue
                }
                self.refresh()
            }
        }
    }

    isolated deinit {
        observationTask?.cancel()
        locateTask?.cancel()
    }

    /// 探し直す。探している途中なら止めて始め直す
    func refresh() {
        locateTask?.cancel()
        generation += 1
        let generation = generation
        let override = settings.gitExecutablePath
        let locate = locate
        if shownOverride != .some(override) {
            state = .locating
        }
        locateTask = Task { [weak self] in
            let result: State
            do {
                let located = try await locate(override)
                result = .found(path: located.url.path(percentEncoded: false), version: located.version ?? "")
            } catch is CancellationError {
                return
            } catch {
                Self.logger.error("Could not locate Git: \(String(describing: error), privacy: .private)")
                result = .failed(Self.reason(for: error))
            }
            guard let self, self.generation == generation else { return }
            self.state = result
            self.shownOverride = .some(override)
            self.locateTask = nil
        }
    }

    /// 探している最中の処理が終わるまで待つ（テスト）
    func waitUntilLocated() async {
        while let task = locateTask {
            await task.value
            if locateTask == task { return }
        }
    }

    /// 使えない理由の文（設定のペインに出す）
    static func reason(for error: any Error) -> String {
        switch error {
        case GitError.gitNotFound(let url?):
            String(
                localized: "“\(url.path(percentEncoded: false))” doesn’t exist.",
                comment: "Shown in Settings when the chosen Git doesn’t exist. The argument is the path"
            )
        case GitError.gitNotFound(nil):
            String(
                localized: "Git isn’t installed. In Terminal, run “xcode-select --install” to install the Command Line Tools for Xcode.",
                comment: "Alert detail when Git isn't installed"
            )
        case GitError.gitNotRunnable(let url):
            String(
                localized: "“\(url.path(percentEncoded: false))” isn’t a Git that MiketaReviewer can run.",
                comment: "Explanation shown in the Changes navigator when the chosen Git can’t be run. The argument is the path"
            )
        case GitError.gitUnsupported(_, let version):
            ChangesPresentation.gitTooOldMessage(found: version)
        default:
            error.localizedDescription
        }
    }
}

extension GitExecutableStatus {
    /// アプリで使う探し方。解決済みのシェル環境を待ってから、手動指定、PATH、`/usr/bin/git` の順に探す（設計書 4.3）
    static func live(shellEnvironment: ShellEnvironment) -> Locate {
        { override in
            let environment = try await shellEnvironment.resolved().environment
            let located = try await GitRepositoryExecutor.locateGit(override: override, environment: environment)
            return Located(url: located.url, version: located.version)
        }
    }
}
