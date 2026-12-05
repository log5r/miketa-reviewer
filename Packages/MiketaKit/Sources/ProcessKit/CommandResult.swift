import Foundation

/// 短命な実行の出力の上限（設計書 4.1）。
public struct OutputLimits: Sendable, Hashable {
    /// 標準出力の上限（バイト）。超えたらプロセスグループを終了して `ProcessError.outputLimitExceeded` を投げる。
    /// 標準出力は解析に使うので、切り詰めた結果は返さない
    public var standardOutput: Int
    /// 標準エラーのうち、末尾に残す長さ（バイト）。標準エラーは終わりまで読み、超えた分は先頭から捨てる
    public var standardError: Int

    public init(standardOutput: Int, standardError: Int) {
        precondition(standardOutput >= 0 && standardError >= 0, "Output limits must not be negative")
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    /// 既定値。どちらも 64 MiB
    public static let standard = OutputLimits(standardOutput: 64 * 1024 * 1024, standardError: 64 * 1024 * 1024)
}

/// 子プロセスの終わり方。
public enum TerminationStatus: Sendable, Hashable {
    /// 終了コードで終わった
    case exited(Int32)
    /// シグナルで終わった（値はシグナルの番号）
    case signaled(Int32)
}

/// 短命な実行の結果（設計書 4.1）。終了コードが 0 以外でも、この形で返す。
public struct CommandResult: Sendable {
    /// 終わり方
    public var status: TerminationStatus
    /// 標準出力の全体
    public var standardOutput: Data
    /// 標準エラーの末尾。`OutputLimits.standardError` を超えた分は先頭から捨てている
    public var standardError: Data
    /// 標準エラーの先頭を捨てたか
    public var isStandardErrorTruncated: Bool

    public init(
        status: TerminationStatus,
        standardOutput: Data,
        standardError: Data,
        isStandardErrorTruncated: Bool = false
    ) {
        self.status = status
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.isStandardErrorTruncated = isStandardErrorTruncated
    }

    /// 終了コード 0 で終わったか
    public var isSuccess: Bool {
        status == .exited(0)
    }
}

/// `ProcessKit` のエラー（設計書 4.1、9 章）。キャンセルはこの型でなく `CancellationError` で投げる。
public enum ProcessError: Error, Sendable, Hashable {
    /// 実行ファイルがない
    case executableNotFound(URL)
    /// 実行ファイルはあるが実行できない（実行権限がない、ディレクトリである、スクリプトのインタプリタがないなど）
    case executableNotRunnable(URL)
    /// 作業ディレクトリに移れない（ない、ディレクトリでない、入る権限がない）
    case workingDirectoryUnavailable(URL)
    /// そのほかの起動の失敗。値は errno（分かるとき）
    case launchFailed(errno: Int32?)
    /// タイムアウトを過ぎたので、プロセスグループを終了した。値は指定したタイムアウト
    case timedOut(Duration)
    /// 標準出力が上限を超えたので、プロセスグループを終了した。値は上限（バイト）
    case outputLimitExceeded(limit: Int)
    /// 入出力、プロセスの監視、標準入力の一時ファイルの失敗。値は errno（分かるとき）。
    /// 長命な実行で、子プロセスが標準入力を閉じた後や終わった後に書いたときも、この値（EPIPE）になる
    case ioFailed(errno: Int32?)
    /// 長命な実行で、標準出力の 1 行が上限を超えたので、プロセスグループを終了した。値は上限（バイト）
    case lineLengthExceeded(limit: Int)
}
