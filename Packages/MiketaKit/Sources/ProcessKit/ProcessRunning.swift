import Foundation

/// 子プロセスの実行（設計書 4.1）。
///
/// - Note: フェーズ 1 では短命な実行（`run`）だけを持つ。長命な実行（`launch` と `LongRunningProcess`）は
///   フェーズ 3 で足す。
public protocol ProcessRunning: Sendable {
    /// 短命な実行。終了を待って、終了の状態と出力を返す。
    ///
    /// - 終了コードが 0 以外でも、シグナルで終わっても投げない。
    /// - `timeout` を過ぎたらプロセスグループを終了して `ProcessError.timedOut` を投げる。
    ///   nil なら時間では止めない（fetch / pull / push。ユーザーのキャンセルで止める）。
    /// - Task がキャンセルされたら、プロセスグループを終了して `CancellationError` を投げる。
    /// - 標準出力が `limits.standardOutput` を超えたら、プロセスグループを終了して
    ///   `ProcessError.outputLimitExceeded` を投げる。
    /// - 投げるのは `ProcessError` か `CancellationError` だけ。
    func run(_ spec: CommandSpec, limits: OutputLimits, timeout: Duration?) async throws -> CommandResult
}

extension ProcessRunning {
    /// 既定の出力の上限（`OutputLimits.standard`）とタイムアウト（60 秒）で実行する
    public func run(_ spec: CommandSpec) async throws -> CommandResult {
        try await run(spec, limits: .standard, timeout: ProcessRunner.defaultTimeout)
    }
}
