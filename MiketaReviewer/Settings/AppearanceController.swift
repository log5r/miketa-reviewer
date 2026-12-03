import AppKit
import Observation

/// 外観の設定（SET-02）をアプリに当てる（設計書 2.2）。
///
/// `AppDelegate` が持ち、`start()` で今の値を当ててから `Observations` で購読し、変わるたびに当て直す。
/// 当てる先は初期化時に受け取る（既定は `NSApp.appearance`。ユニットテストはホストの外観を変えない偽物を渡す）。
final class AppearanceController {
    /// 外観を当てる。nil ならシステムに従う
    typealias Apply = @MainActor (NSAppearance?) -> Void

    let settings: AppSettings
    private let apply: Apply
    private var task: Task<Void, Never>?
    /// 最後に当てた値（同じ値を当て直さない）
    private(set) var appliedAppearance: AppAppearance?

    init(settings: AppSettings, apply: @escaping Apply = AppearanceController.applyToApplication) {
        self.settings = settings
        self.apply = apply
    }

    isolated deinit {
        task?.cancel()
    }

    /// 今の値を当て、以後の変化を購読する。2 回目以降は何もしない
    func start() {
        guard task == nil else { return }
        applyIfChanged(settings.appearance)
        let settings = settings
        task = Task { [weak self] in
            for await appearance in Observations({ settings.appearance }) {
                guard let self else { return }
                self.applyIfChanged(appearance)
            }
        }
    }

    private func applyIfChanged(_ appearance: AppAppearance) {
        guard appearance != appliedAppearance else { return }
        appliedAppearance = appearance
        apply(appearance.appearanceName.flatMap(NSAppearance.init(named:)))
    }

    /// アプリ全体の外観を変える。ウィンドウとエディタの色（動的な色）は AppKit が描き直す（設計書 8.1）
    static func applyToApplication(_ appearance: NSAppearance?) {
        NSApp.appearance = appearance
    }
}
