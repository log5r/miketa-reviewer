import Foundation
import Subprocess
import System

/// 短命な実行の結果。
///
/// - Note: プロジェクトの骨組みの段階で swift-subprocess との配線を確かめるために置いた最小の型である。
///   フェーズ 1 で設計書 4.1 の `CommandResult` として作り直す。
public struct CommandResult: Sendable {
    /// 正常に終了したときの終了コード。シグナルで終了したときは nil
    public var exitCode: Int32?
    /// 標準出力の全体
    public var standardOutput: Data
}

/// 実行ファイルを 1 回実行して、終了を待つ。設計書 4.1 の短命な実行（`ProcessRunning.run`）のごく一部に当たる。
///
/// - Note: プロジェクトの骨組みの段階で置いた最小の実装である。出力の上限は固定で、タイムアウト、
///   キャンセル時のプロセスグループの終了、環境の指定、標準入力は持たない。フェーズ 1 で設計書 4.1 の
///   `ProcessRunning` の実装に置き換える。
public struct ProcessRunner: Sendable {
    /// 標準出力の上限（設計書 4.1 の短命な実行の既定値）
    public static let outputLimit = 64 * 1024 * 1024

    public init() {}

    /// `executable` を `arguments` で実行し、終了コードと標準出力を返す。
    /// 標準入力は空、標準エラーは捨てる。終了コードが 0 以外でも投げない。
    public func run(
        executable: URL,
        arguments: [String] = [],
        workingDirectory: URL? = nil
    ) async throws -> CommandResult {
        let result = try await Subprocess.run(
            .path(FilePath(executable.path(percentEncoded: false))),
            arguments: Arguments(arguments),
            workingDirectory: workingDirectory.map { FilePath($0.path(percentEncoded: false)) },
            output: .data(limit: Self.outputLimit),
            error: .discarded
        )
        let exitCode: Int32? = switch result.terminationStatus {
        case .exited(let code): code
        case .signaled: nil
        }
        return CommandResult(exitCode: exitCode, standardOutput: result.standardOutput)
    }
}
