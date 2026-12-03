import Foundation
import ProcessKit

/// 実行した git のコマンドの記録（設計書 4.5、仕様 GIT-08）。
///
/// 失敗の詳細（「詳細を表示」）に使う。環境変数（名前も値も）と標準入力の内容は持たない。
/// 記録の一覧（`CommandLog`、GIT-24）はフェーズ 4 で作る。
public struct CommandRecord: Sendable, Hashable {
    /// 実行のきっかけ
    public enum Origin: Sendable, Hashable {
        /// ユーザーの操作
        case user
        /// 自動の読み取り（状態の更新など）
        case background
        /// スナップショットの記録と復元
        case snapshot
    }

    /// 出力の末尾として残す長さ（バイト）
    public static let tailLength = 64 * 1024

    public var startedAt: Date
    public var duration: Duration
    public var executable: URL
    /// 共通の引数を含め、実行したとおりの引数
    public var arguments: [String]
    public var workingDirectory: URL
    /// 終わる前に止めた（タイムアウト、出力の上限）、または起動できなかったときは nil
    public var status: TerminationStatus?
    /// 標準出力の末尾（`tailLength` まで）
    public var standardOutputTail: Data
    /// 標準エラーの末尾（`tailLength` まで）
    public var standardErrorTail: Data
    public var isStandardOutputTruncated: Bool
    public var isStandardErrorTruncated: Bool
    public var origin: Origin

    public init(
        startedAt: Date,
        duration: Duration,
        executable: URL,
        arguments: [String],
        workingDirectory: URL,
        status: TerminationStatus?,
        standardOutputTail: Data = Data(),
        standardErrorTail: Data = Data(),
        isStandardOutputTruncated: Bool = false,
        isStandardErrorTruncated: Bool = false,
        origin: Origin
    ) {
        self.startedAt = startedAt
        self.duration = duration
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.status = status
        self.standardOutputTail = standardOutputTail
        self.standardErrorTail = standardErrorTail
        self.isStandardOutputTruncated = isStandardOutputTruncated
        self.isStandardErrorTruncated = isStandardErrorTruncated
        self.origin = origin
    }

    /// 終了コード。シグナルで終わった、または終わる前に止めたときは nil
    public var exitCode: Int32? {
        if case .exited(let code) = status { code } else { nil }
    }

    /// 出力の末尾を `tailLength` に切り詰める
    static func tail(of data: Data) -> (bytes: Data, isTruncated: Bool) {
        guard data.count > tailLength else { return (data, false) }
        return (Data(data.suffix(tailLength)), true)
    }
}
