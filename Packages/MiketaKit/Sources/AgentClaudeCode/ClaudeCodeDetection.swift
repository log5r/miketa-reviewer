import AgentKit
import Foundation

/// 対応する `claude` の版の範囲（AG-22。設計書 6.8）。範囲はここだけに置く
public enum ClaudeCodeCompatibility {
    /// 最低版。コーデックの記録（T58）を採った版（計画 3 の M3）
    public static let minimumVersion = AgentVersion([2, 1, 337])
    /// 検証済みの範囲の上端。完了確認（T78）で確かめた版まで広げる
    public static let verifiedUpTo = AgentVersion([2, 1, 337])

    public static func evaluate(_ version: AgentVersion?) -> AgentDetection.Compatibility {
        AgentDetection.Compatibility(version: version, minimum: minimumVersion, verifiedUpTo: verifiedUpTo)
    }
}

/// `claude auth status` の出力の読み方（AG-14、AG-29。設計書 6.8）。
///
/// 出力は JSON（`loggedIn` のほか、アカウントの情報を含む）で、未ログインのときは終了コード 1。ログインの方式
/// （`authMethod` など）は判定に使わない。出力はアカウントの情報を含むので、ログやエラーに出さない
public enum ClaudeCodeAuthStatus {
    public static func loginState(exitCode: Int32, standardOutput: Data) -> AgentDetection.LoginState {
        let loggedIn = JSONValue(parsing: standardOutput)?["loggedIn"]?.boolValue
        switch (exitCode, loggedIn) {
        case (0, true?):
            return .loggedIn
        case (_, false?), (1, nil):
            return .notLoggedIn
        default:
            return .unknown
        }
    }
}
