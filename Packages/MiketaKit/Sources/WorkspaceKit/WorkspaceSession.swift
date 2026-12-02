import Foundation
import Observation

/// 1 つのワークスペース（開いたフォルダ）の状態を束ねるモデル（設計書 2.2）。
///
/// ウィンドウごとに 1 つ作り、ウィンドウ内の部品は初期化時にこれを受け取る。ホスト、ファイルツリー、
/// 文書、信頼の状態などは後続のタスクで足す。現時点ではルートの URL だけを持つ。
@MainActor
@Observable
public final class WorkspaceSession {
    /// ワークスペースのルートのフォルダ。
    ///
    /// 呼び出し側がシンボリックリンクを解決した絶対パスのファイル URL を渡す。本型は検証も正規化もしない。
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }
}
