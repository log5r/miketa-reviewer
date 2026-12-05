import Foundation

/// 子プロセスの実行（設計書 4.1）。
///
/// - Note: 短命な実行（`run`）と、進捗を受け取りながらの短命な実行（T32）と、長命な実行（`launch`。T56）を持つ。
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

    /// 進捗を受け取りながらの短命な実行（設計書 4.1）。`run` と同じく終了を待って結果を返し、その間、
    /// 標準エラーを 1 行ずつ `onStandardErrorLine` に渡す。
    ///
    /// - 行の区切りは `\n` と `\r`。区切りの文字は含めず、空の行は渡さない。区切りのない最後の行も渡す。
    /// - 区切りが来ないまま 64 KiB を超えた行は、64 KiB ごとに分けて渡す。
    /// - `onStandardErrorLine` は標準エラーを読む Task から順に呼ぶ。すべての呼び出しは、戻る（投げる）前に終わる。
    /// - 結果、出力の上限、タイムアウト、キャンセル、投げるエラーは `run` と同じ。
    func run(
        _ spec: CommandSpec,
        limits: OutputLimits,
        timeout: Duration?,
        onStandardErrorLine: @escaping @Sendable (Data) -> Void
    ) async throws -> CommandResult

    /// 長命な実行（設計書 4.1）。子プロセスが起動したら戻る。標準入力はパイプで、`LongRunningProcess.write` で書く。
    ///
    /// - 起動の失敗は短命な実行と同じ `ProcessError` で投げる。呼ぶ前に Task がキャンセルされていたら
    ///   `CancellationError` を投げる。
    /// - 子プロセスは呼び出した Task が終わっても動き続ける。終えるのは `LongRunningProcess.terminate(grace:)`、
    ///   または標準出力の行を読む Task のキャンセル。
    func launch(_ spec: CommandSpec, limits: LaunchLimits) async throws -> any LongRunningProcess
}

extension ProcessRunning {
    /// 既定の上限（`LaunchLimits.standard`）で長命な実行を起動する
    public func launch(_ spec: CommandSpec) async throws -> any LongRunningProcess {
        try await launch(spec, limits: .standard)
    }

    /// 既定の実装。起動できない（短命な実行だけを使うテストの偽物用）
    public func launch(_ spec: CommandSpec, limits: LaunchLimits) async throws -> any LongRunningProcess {
        throw ProcessError.launchFailed(errno: ENOTSUP)
    }

    /// 既定の出力の上限（`OutputLimits.standard`）とタイムアウト（60 秒）で実行する
    public func run(_ spec: CommandSpec) async throws -> CommandResult {
        try await run(spec, limits: .standard, timeout: ProcessRunner.defaultTimeout)
    }

    /// 既定の実装。`run` の結果の標準エラーを、終わってからまとめて行に分けて渡す（テストの偽物用）
    public func run(
        _ spec: CommandSpec,
        limits: OutputLimits,
        timeout: Duration?,
        onStandardErrorLine: @escaping @Sendable (Data) -> Void
    ) async throws -> CommandResult {
        let result = try await run(spec, limits: limits, timeout: timeout)
        for line in LineSplitter.lines(in: result.standardError) {
            onStandardErrorLine(line)
        }
        return result
    }
}
