import Foundation

/// 長命な実行の上限（設計書 4.1）。
public struct LaunchLimits: Sendable, Hashable {
    /// 標準出力の 1 行の上限（バイト。区切りは含めない）。超えたら標準出力の列は
    /// `ProcessError.lineLengthExceeded` で終わり、プロセスグループを終了する
    public var maximumLineLength: Int
    /// 標準エラーの末尾を残す長さ（バイト）。`LongRunningProcess.standardErrorTail()` で読む
    public var standardErrorTail: Int

    public init(maximumLineLength: Int, standardErrorTail: Int) {
        precondition(maximumLineLength > 0, "The maximum line length must be positive")
        precondition(standardErrorTail >= 0, "The standard error tail must not be negative")
        self.maximumLineLength = maximumLineLength
        self.standardErrorTail = standardErrorTail
    }

    /// 1 行は 64 MiB まで、標準エラーは末尾 64 KiB を残す
    public static let standard = LaunchLimits(maximumLineLength: 64 * 1024 * 1024, standardErrorTail: 64 * 1024)
}

/// 標準エラーの末尾（設計書 4.1）
public struct StandardErrorTail: Sendable, Hashable {
    /// 末尾のバイト列
    public var bytes: Data
    /// 上限を超えた分を先頭から捨てたか
    public var isTruncated: Bool

    public init(bytes: Data, isTruncated: Bool) {
        self.bytes = bytes
        self.isTruncated = isTruncated
    }
}

/// 長く動く子プロセス（設計書 3.6、4.1）。エージェントの CLI のように、標準入力に書き、標準出力と標準エラーを
/// 行ごとに読む。
///
/// - 標準出力の行は `\n` で区切る。区切りの文字と、行末の `\r` は含めない。空の行は渡さない。区切りのない
///   最後の行も渡す。1 行が `LaunchLimits.maximumLineLength` を超えたら、列は `ProcessError.lineLengthExceeded`
///   で終わり、プロセスグループを終了する。
/// - 標準エラーの行は、短命な実行の進捗（`run(_:limits:timeout:onStandardErrorLine:)`）と同じく `\n` と `\r` で
///   区切り、64 KiB を超えた行は分けて渡す。読まれない行は新しい 1,000 行だけを残す。末尾は別に
///   `standardErrorTail()` で読める。
/// - 標準出力の列を読む Task がキャンセルされたら、プロセスグループを終了する。
/// - 子プロセスが自分で終わったときは、残った子孫に触れない（短命な実行と同じ）。
/// - 参照を捨てても子プロセスは終わらない。使い終えたら `terminate(grace:)` を呼ぶ。
public protocol LongRunningProcess: AnyObject, Sendable {
    /// 子プロセスの pid（プロセスグループ ID と同じ）
    var processIdentifier: Int32 { get }
    /// 標準出力の行。子プロセスが標準出力を閉じたら終わる
    var stdoutLines: AsyncThrowingStream<Data, any Error> { get }
    /// 標準エラーの行。子プロセスが標準エラーを閉じたら終わる
    var stderrLines: AsyncThrowingStream<Data, any Error> { get }

    /// 標準入力に書く。呼んだ順に書き、書き終えてから戻る。子プロセスが標準入力を閉じた後、終わった後、
    /// `closeStandardInput()` の後は `ProcessError.ioFailed` を投げる（アプリは SIGPIPE で終わらない）
    func write(_ data: Data) async throws
    /// 標準入力を閉じる。それまでの書き込みが終わってから閉じる。2 回目からは何もしない
    func closeStandardInput() async
    /// 子プロセスが終わるのを待ち、終了の状態を返す
    func waitUntilExit() async -> TerminationStatus
    /// 標準エラーの末尾。子プロセスが動いている間も、それまでに読んだ分を返す
    func standardErrorTail() async -> StandardErrorTail
    /// プロセスグループへ TERM を送り、`grace` のうちにグループのすべてのプロセスが終わらなければ KILL を送る。
    /// 終了を見届けて、終了の状態を返す。もう終わっていれば何も送らずに返す
    func terminate(grace: Duration) async -> TerminationStatus
}
