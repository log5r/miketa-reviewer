import Foundation

/// エージェントのプロバイダ（設計書 6.1）。Claude Code と Codex の実装がある
public protocol AgentProvider: Sendable {
    var id: AgentProviderID { get }
    /// CLI のパス、版、対応範囲との比較、ログインの状態（AG-14、AG-22、AG-29）
    func detect() async -> AgentDetection
    /// 作業ディレクトリのセッションの一覧（AG-10）。プロバイダが外部の一覧を持たなければ空
    func listSessions(cwd: URL) async throws -> [AgentSessionSummary]
    /// 新しいセッションを始める。CLI が起動して初期化を終えたら返る
    func startSession(_ config: AgentSessionConfig) async throws -> any AgentSession
    /// 以前のセッションを再開する
    func resumeSession(_ id: AgentSessionID, config: AgentSessionConfig) async throws -> any AgentSession
}

/// エージェントのセッション（設計書 6.1）。P0 では 1 ウィンドウに 1 つ
public protocol AgentSession: AnyObject, Sendable {
    var id: AgentSessionID { get }
    /// 初期化の応答から作る（AG-28）。変わったら `capabilitiesChanged` が届く
    var capabilities: AgentCapabilities { get async }
    /// 出来事の列。`terminated` の後に終わる。1 つのセッションで 1 度だけ読む
    var events: AsyncStream<AgentEvent> { get }
    /// 本文を送る。受理されたら返る。ターンの終わりは `turnEnded` で知る
    func prompt(_ content: [PromptContent]) async throws -> TurnID
    /// 権限要求に応える
    func respond(to request: PermissionRequestID, with decision: PermissionDecision) async throws
    /// ターンを止める。セッションは続く（AG-03）
    func interrupt() async throws
    /// 権限モードを切り替える（AG-08）
    func setMode(_ mode: AgentModeID) async throws
    /// モデルと推論の強さを切り替える（AG-09）。`effort` が nil なら推論の強さは変えない
    func setModel(_ model: AgentModelID, effort: ReasoningEffort?) async throws
    /// セッションを閉じ、CLI を終える。`terminated(.closed)` が届く
    func close() async
}

/// セッションを始めるときの指定
public struct AgentSessionConfig: Sendable, Hashable {
    /// 作業ディレクトリ（ワークスペースのフォルダ。仕様 4.6）
    public var workingDirectory: URL
    /// 最初の権限モード。nil ならプロバイダの既定
    public var mode: AgentModeID?
    /// 最初のモデル。nil ならプロバイダの既定
    public var model: AgentModelID?
    /// 最初の推論の強さ。nil ならプロバイダの既定
    public var effort: ReasoningEffort?

    public init(workingDirectory: URL, mode: AgentModeID? = nil, model: AgentModelID? = nil, effort: ReasoningEffort? = nil) {
        self.workingDirectory = workingDirectory
        self.mode = mode
        self.model = model
        self.effort = effort
    }
}

/// セッションの一覧の項目（AG-10）
public struct AgentSessionSummary: Sendable, Hashable {
    public var id: AgentSessionID
    public var provider: AgentProviderID
    /// 題名（最初の発言など）。分からなければ nil
    public var title: String?
    /// 最後に更新した日時
    public var updatedAt: Date?

    public init(id: AgentSessionID, provider: AgentProviderID, title: String?, updatedAt: Date?) {
        self.id = id
        self.provider = provider
        self.title = title
        self.updatedAt = updatedAt
    }
}

// MARK: - プロンプト

/// 送る内容の 1 つ（ACP の ContentBlock の text と resource_link に当たる）
public enum PromptContent: Sendable, Hashable, Codable {
    /// 本文
    case text(String)
    /// ファイルやフォルダの参照（AG-05、FT-07、DF-16）
    case reference(FileReference)
}

/// ファイルやフォルダの参照
public struct FileReference: Sendable, Hashable {
    /// 作業ディレクトリからの相対パス（`/` 区切り）
    public var path: String
    /// 1 始まりの行の範囲（両端を含む）。nil ならファイル全体（フォルダでは常に nil）
    public var lines: ClosedRange<Int>?
    /// フォルダか
    public var isDirectory: Bool

    public init(path: String, lines: ClosedRange<Int>? = nil, isDirectory: Bool = false) {
        precondition(lines.map { $0.lowerBound >= 1 } ?? true, "Line numbers start at 1")
        self.path = path
        self.lines = isDirectory ? nil : lines
        self.isDirectory = isDirectory
    }
}

// MARK: - 能力

/// セッションの能力（設計書 6.1。AG-28）。UI はこれを見て出し分け、プロバイダの種類で分岐しない
public struct AgentCapabilities: Sendable, Hashable {
    /// 権限モードの候補
    public var modes: [AgentMode]
    public var currentMode: AgentModeID?
    /// ターンの外で権限モードを切り替えられるか
    public var canSwitchMode: Bool
    /// モデルの候補
    public var models: [AgentModel]
    public var currentModel: AgentModelID?
    /// セッションの途中でモデルを切り替えられるか
    public var canSwitchModel: Bool
    /// 今の推論の強さ（分かるとき）
    public var currentEffort: ReasoningEffort?
    /// セッションの途中で推論の強さを変えられるか（仕様 10.1 の未確認事項）。偽なら開始のときだけ選ぶ
    public var canChangeEffortDuringSession: Bool
    /// 思考の本文が届くか（AG-02。Claude Code では非公開のフラグが要る）
    public var showsThinking: Bool
    /// スラッシュコマンドの一覧（AG-17。名前だけ）
    public var slashCommands: [String]

    public init(
        modes: [AgentMode] = [],
        currentMode: AgentModeID? = nil,
        canSwitchMode: Bool = false,
        models: [AgentModel] = [],
        currentModel: AgentModelID? = nil,
        canSwitchModel: Bool = false,
        currentEffort: ReasoningEffort? = nil,
        canChangeEffortDuringSession: Bool = false,
        showsThinking: Bool = false,
        slashCommands: [String] = []
    ) {
        self.modes = modes
        self.currentMode = currentMode
        self.canSwitchMode = canSwitchMode
        self.models = models
        self.currentModel = currentModel
        self.canSwitchModel = canSwitchModel
        self.currentEffort = currentEffort
        self.canChangeEffortDuringSession = canChangeEffortDuringSession
        self.showsThinking = showsThinking
        self.slashCommands = slashCommands
    }
}

/// 権限モード（AG-08）
public struct AgentMode: Sendable, Hashable {
    public var id: AgentModeID
    /// 表示名（プロバイダが返すもの。なければ ID から UI が作る）
    public var name: String?
    /// 権限確認を省くモードか。選ぶときに警告を伴う明示的な操作を求める（AG-08。M9）
    public var skipsPermissionPrompts: Bool

    public init(id: AgentModeID, name: String? = nil, skipsPermissionPrompts: Bool = false) {
        self.id = id
        self.name = name
        self.skipsPermissionPrompts = skipsPermissionPrompts
    }
}

/// モデル（AG-09）
public struct AgentModel: Sendable, Hashable {
    public var id: AgentModelID
    public var name: String?
    public var description: String?
    /// 選べる推論の強さ。空なら選べない
    public var efforts: [ReasoningEffort]

    public init(id: AgentModelID, name: String? = nil, description: String? = nil, efforts: [ReasoningEffort] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.efforts = efforts
    }
}

// MARK: - 検出

/// CLI の検出の結果（AG-14、AG-22、AG-29。設計書 6.8）
public struct AgentDetection: Sendable, Hashable {
    public var provider: AgentProviderID
    /// 見つけた実行ファイル。見つからなければ nil
    public var executable: URL?
    /// 見つけた方法
    public var source: Source?
    /// `--version` の出力から読んだ版（読めなければ nil）
    public var version: AgentVersion?
    /// 対応する版の範囲との比較
    public var compatibility: Compatibility
    /// ログインの状態
    public var login: LoginState
    /// 探索の失敗（手動指定の誤りなど）。見つからなかっただけなら nil
    public var locateFailure: LocateFailure?

    public init(
        provider: AgentProviderID,
        executable: URL?,
        source: Source?,
        version: AgentVersion?,
        compatibility: Compatibility,
        login: LoginState,
        locateFailure: LocateFailure? = nil
    ) {
        self.provider = provider
        self.executable = executable
        self.source = source
        self.version = version
        self.compatibility = compatibility
        self.login = login
        self.locateFailure = locateFailure
    }

    /// 探索の失敗
    public enum LocateFailure: Sendable, Hashable {
        /// 手動指定のパスにファイルがない（絶対パスでないときも含む）
        case overrideNotFound(URL)
        /// 手動指定のパスのファイルを実行できない
        case overrideNotRunnable(URL)
        /// シェル環境の取得などで探せなかった
        case failed
    }

    /// 使えない理由（AG-14、AG-22）。UI は理由ごとに対処を示す。使えるなら nil
    public enum Problem: Sendable, Hashable {
        /// 手動指定が誤っている（設定で直す）
        case invalidOverride(LocateFailure)
        /// 見つからない（導入の手順を示す）
        case notFound
        /// 版を読めない（`--version` が失敗した、時間内に終わらない）
        case versionUnknown
        /// 最低版より古い（更新の手順を示す）
        case tooOld(installed: AgentVersion, minimum: AgentVersion)
        /// ログインしていない（ログインの手順を示す）
        case notLoggedIn
    }

    /// 使えない理由。複数あれば、利用者が先に直すものを返す（手動指定 → 未導入 → 版 → ログイン）
    public var problem: Problem? {
        if let locateFailure, locateFailure != .failed {
            return .invalidOverride(locateFailure)
        }
        guard executable != nil else { return .notFound }
        switch compatibility {
        case .tooOld(let minimum):
            if let version { return .tooOld(installed: version, minimum: minimum) }
            return .versionUnknown
        case .unknown:
            return .versionUnknown
        case .verified, .newerThanVerified:
            break
        }
        return login == .notLoggedIn ? .notLoggedIn : nil
    }

    public enum Source: Sendable, Hashable {
        /// 設定の手動指定
        case override
        /// シェル環境の PATH
        case path
        /// よく使われる場所（設計書 4.3）
        case wellKnownLocation
    }

    /// 対応する版の範囲との比較（AG-22）
    public enum Compatibility: Sendable, Hashable {
        /// 版を範囲と比べる。版が分からなければ `unknown`
        public init(version: AgentVersion?, minimum: AgentVersion, verifiedUpTo: AgentVersion) {
            guard let version else {
                self = .unknown
                return
            }
            if version < minimum {
                self = .tooOld(minimum: minimum)
            } else if version > verifiedUpTo {
                self = .newerThanVerified(verifiedUpTo: verifiedUpTo)
            } else {
                self = .verified
            }
        }

        /// 検証済みの範囲にある
        case verified
        /// 検証済みの範囲より新しい。警告を出して使う
        case newerThanVerified(verifiedUpTo: AgentVersion)
        /// 最低版より古い。使わない
        case tooOld(minimum: AgentVersion)
        /// 見つからない、版が読めないなど
        case unknown
    }

    /// ログインの状態（AG-29。ログインの方式は判定に使わない）
    public enum LoginState: Sendable, Hashable {
        case loggedIn
        case notLoggedIn
        /// 確かめられなかった（タイムアウトなど）
        case unknown
    }

    /// セッションを始められるか（見つかり、範囲内か新しく、未ログインでない）
    public var isUsable: Bool {
        problem == nil
    }
}

/// CLI の版（`2.1.337` のような数の並び）
public struct AgentVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var components: [Int]

    public init(_ components: [Int]) {
        self.components = components
    }

    /// `2.1.337` のような文字列から作る。先頭の数の並びだけを読み、後ろ（` (Claude Code)` など）は無視する
    public init?(parsing text: String) {
        let trimmed = text.drop(while: { !$0.isNumber })
        let numeric = trimmed.prefix(while: { $0.isNumber || $0 == "." })
        let components = numeric.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !components.isEmpty, components.allSatisfy({ $0 != nil }) else { return nil }
        self.components = components.map { $0! }
    }

    public static func < (lhs: AgentVersion, rhs: AgentVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public static func == (lhs: AgentVersion, rhs: AgentVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    public func hash(into hasher: inout Hasher) {
        var trimmed = components
        while trimmed.last == 0 { trimmed.removeLast() }
        hasher.combine(trimmed)
    }

    public var description: String {
        components.map(String.init).joined(separator: ".")
    }
}

// MARK: - 記録の形（設計書 6.5）

extension FileReference: Codable {
    private enum CodingKeys: String, CodingKey {
        case path, firstLine, lastLine, isDirectory
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let path = try container.decode(String.self, forKey: .path)
        let isDirectory = try container.decodeIfPresent(Bool.self, forKey: .isDirectory) ?? false
        let first = try container.decodeIfPresent(Int.self, forKey: .firstLine)
        let last = try container.decodeIfPresent(Int.self, forKey: .lastLine)
        // 行の範囲が正しくなければ、ファイル全体の参照として読む
        var lines: ClosedRange<Int>?
        if let first, let last, first >= 1, first <= last {
            lines = first...last
        }
        self.init(path: path, lines: lines, isDirectory: isDirectory)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        try container.encodeIfPresent(lines?.lowerBound, forKey: .firstLine)
        try container.encodeIfPresent(lines?.upperBound, forKey: .lastLine)
        if isDirectory {
            try container.encode(true, forKey: .isDirectory)
        }
    }
}
