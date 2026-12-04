import Foundation

/// リモートとのやり取り（設計書 5.1。仕様 GIT-06、GIT-07、GIT-08、NFR-12）。
///
/// fetch・pull・push は進捗のストリームを返す。消費をやめる（Task のキャンセル）と git を止める。
/// 資格情報は受け取らず、保存しない。認証は git の credential helper と ssh-agent に任せる。
public protocol GitRemoteOperating: Sendable {
    /// リモートの名前
    func remotes() async throws -> [String]

    /// すべてのリモートから取ってくる（`fetch --all`。設定に従う）
    func fetch() -> AsyncThrowingStream<RemoteEvent, any Error>

    /// 上流から取り込む（方式は git の設定に従う）。競合で止まったら `.stopped` を流して正常に終える
    func pull() -> AsyncThrowingStream<RemoteEvent, any Error>

    /// ブランチを push する
    func push(_ request: PushRequest) -> AsyncThrowingStream<RemoteEvent, any Error>
}

/// fetch・pull・push の途中で届くもの
public enum RemoteEvent: Sendable, Hashable {
    /// git の進捗の 1 行
    case progress(RemoteProgress)
    /// pull が競合で止まり、マージかリベースが進行中になった
    case stopped(InProgressOperation)
}

/// git の進捗の 1 行（「Receiving objects:  45% (9/20)」など）
public struct RemoteProgress: Sendable, Hashable {
    /// 前後の空白を除いた行
    public var line: String
    /// 段階の名前（「Receiving objects」。`remote: ` は除く）。割合がなければ nil
    public var phase: String?
    /// 0...1。割合がなければ nil
    public var fraction: Double?

    public init(line: String, phase: String? = nil, fraction: Double? = nil) {
        self.line = line
        self.phase = phase
        self.fraction = fraction
    }

    /// 1 行を読む。空なら nil
    public init?(parsing text: String) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        self.line = line
        var body = Substring(line)
        if body.hasPrefix("remote: ") {
            body = body.dropFirst("remote: ".count)
        }
        // 「段階: NN% (…)」
        guard let colon = body.firstIndex(of: ":") else { return }
        let rest = body[body.index(after: colon)...].drop { $0 == " " }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, rest.dropFirst(digits.count).first == "%", let percent = Int(digits), percent <= 100 else { return }
        phase = String(body[..<colon])
        fraction = Double(percent) / 100
    }
}

/// push の指定
public struct PushRequest: Sendable, Hashable {
    public var remote: String
    /// ローカルのブランチの短い名前
    public var branch: String
    /// リモートのブランチの短い名前。nil なら `branch` と同じ
    public var remoteBranch: String?
    /// 上流に設定する（上流のないブランチの初めての push）
    public var setsUpstream: Bool
    public var force: ForcePush

    public init(remote: String, branch: String, remoteBranch: String? = nil, setsUpstream: Bool = false, force: ForcePush = .none) {
        self.remote = remote
        self.branch = branch
        self.remoteBranch = remoteBranch
        self.setsUpstream = setsUpstream
        self.force = force
    }
}

/// 強制プッシュ（仕様 GIT-06。force-with-lease だけ）
public enum ForcePush: Sendable, Hashable {
    case none
    /// リモートのブランチが `expected` を指しているときだけ置き換える。nil はブランチがないこと
    case withLease(expected: ObjectID?)
}

/// リモートの失敗の分類を持つエラー（T48。設計書 5.1）。
///
/// `GitCLI` の `GitError` が準拠する。`WorkspaceKit` は、これで push の拒否を見分けて強制プッシュを勧める
public protocol RemoteFailureReporting: Error {
    /// 分類できたリモートの失敗。分類できない失敗なら nil
    var remoteFailure: RemoteFailure? { get }
}

/// 分類できたリモートの失敗（仕様 GIT-07）
public enum RemoteFailure: Sendable, Hashable {
    case authentication(AuthenticationFailure)
    case pushRejected(PushRejection)
}

public enum AuthenticationFailure: Sendable, Hashable, CaseIterable {
    /// HTTPS の資格情報がない、または違う
    case httpsCredentials
    /// SSH の鍵で認証できない
    case sshKey
    /// SSH のホスト鍵を確かめられない（未知、または変わった）
    case hostKey
}

public enum PushRejection: Sendable, Hashable, CaseIterable {
    /// リモートに手元にないコミットがある（non-fast-forward、fetch first）
    case nonFastForward
    /// force-with-lease の期待と、リモートのブランチが違う
    case staleLease
}

/// リモートの選び方（計画 2 の K11）
public enum GitRemotes {
    /// 上流のないブランチの push 先。リモートが 1 つならそれ、`origin` があれば `origin`、どちらでもなければ nil（UI が選ばせる）
    public static func defaultPushRemote(among remotes: [String]) -> String? {
        if remotes.count == 1 { return remotes[0] }
        return remotes.contains("origin") ? "origin" : nil
    }
}
