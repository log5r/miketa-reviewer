import Foundation
import GitKit
import ProcessKit

/// git の 1 回の実行の指定（設計書 4.4）。
public struct GitCommand: Sendable {
    /// リポジトリへの触れ方
    public enum Access: Sendable, Hashable {
        /// 状態の読み取り。並行に走らせ、`GIT_OPTIONAL_LOCKS=0` を付ける
        case read
        /// インデックス、作業ツリー、参照を変える操作とスナップショット。直列にする
        case write
    }

    /// git に渡す引数。共通の引数（`--no-pager` など）は含めない
    public var arguments: [String]
    public var access: Access
    public var origin: CommandRecord.Origin
    /// 標準入力の内容。nil なら `/dev/null`
    public var standardInput: Data?
    /// 成功とみなす終了コード。これ以外の終了は `GitError.commandFailed`
    public var acceptedExitCodes: Set<Int32>
    /// nil なら時間では止めない（fetch・pull・push。ユーザーのキャンセルで止める）
    public var timeout: Duration?
    public var limits: OutputLimits
    /// 標準エラーの行（進捗）を受け取る（設計書 4.1）
    public var onProgress: (@Sendable (Data) -> Void)?
    /// この実行に限って足す環境変数。共通の環境と `environmentOverrides` の後に足す（設計書 4.4。T36）
    public var environment: [String: String] = [:]
    /// この実行に限って足す git の設定。`GIT_CONFIG_COUNT` などで渡す（設計書 4.4。T36）
    public var configuration: [(key: String, value: String)] = []

    public init(
        _ arguments: [String],
        access: Access,
        origin: CommandRecord.Origin = .user,
        standardInput: Data? = nil,
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration? = ProcessRunner.defaultTimeout,
        limits: OutputLimits = .standard,
        onProgress: (@Sendable (Data) -> Void)? = nil
    ) {
        self.arguments = arguments
        self.access = access
        self.origin = origin
        self.standardInput = standardInput
        self.acceptedExitCodes = acceptedExitCodes
        self.timeout = timeout
        self.limits = limits
        self.onProgress = onProgress
    }
}

/// 成功した実行の結果
public struct GitOutput: Sendable {
    public var exitCode: Int32
    public var standardOutput: Data
    /// 標準エラーの末尾（`GitCommand.limits.standardError` まで）
    public var standardError: Data
    public var record: CommandRecord

    public init(exitCode: Int32, standardOutput: Data, standardError: Data, record: CommandRecord) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.record = record
    }
}

/// `GitCLI` のエラー（設計書 4.4、9 章）。キャンセルはこの型でなく `CancellationError` で投げる。
public enum GitError: Error, Sendable, Hashable {
    /// git が見つからない。nil は PATH にもシムにもない（シムを確かめられないときを含む）。
    /// URL は手動指定（SET-05）のパスにない
    case gitNotFound(URL?)
    /// 手動指定のパスが実行できない、または手動指定のシムを確かめられない
    case gitNotRunnable(URL)
    /// 最低版（`GitVersion.minimum`）より古い、または版を確かめられない（仕様 SET-05）。
    /// version は `--version` の行。取れなければ nil
    case gitUnsupported(URL, version: String?)
    /// 成功とみなさない終了コードか、シグナルで終わった
    case commandFailed(CommandRecord)
    /// 起動の失敗、タイムアウト、出力の上限
    case processFailed(ProcessError, CommandRecord)
    /// 出力を解析できない
    case parseFailed(GitParseError)
    /// fetch・pull・push の失敗のうち、原因を分類できたもの（認証、push の拒否。設計書 5.1。仕様 GIT-07）
    case remoteFailed(RemoteFailure, CommandRecord)
}

extension GitError: RemoteFailureReporting {
    public var remoteFailure: RemoteFailure? {
        if case .remoteFailed(let failure, _) = self { failure } else { nil }
    }
}
