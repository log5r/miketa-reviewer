/// リポジトリのルートからの相対パス（設計書 5.2）。
///
/// git の出力をバイト列のまま持ち、UTF-8 として解釈できないパスも失わない。git に渡すときは `bytes` を使う。
public struct RepoPath: Sendable, Hashable, Comparable {
    public let bytes: [UInt8]

    public init(bytes: some Sequence<UInt8>) {
        self.bytes = Array(bytes)
    }

    public init(_ string: String) {
        bytes = Array(string.utf8)
    }

    /// 表示用の文字列。UTF-8 でないバイトは U+FFFD にする
    public var string: String {
        String(decoding: bytes, as: UTF8.self)
    }

    public var isValidUTF8: Bool {
        String(validating: bytes, as: UTF8.self) != nil
    }

    /// バイト列の辞書順（git のインデックスと同じ順）
    public static func < (lhs: RepoPath, rhs: RepoPath) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }
}

extension RepoPath: CustomStringConvertible {
    public var description: String { string }
}

/// オブジェクト ID。SHA-1（40 桁）か SHA-256（64 桁）の小文字の 16 進
public struct ObjectID: Sendable, Hashable, CustomStringConvertible {
    public let hex: String

    /// 形の合わない値は nil
    public init?(hex: some StringProtocol) {
        guard hex.utf8.count == 40 || hex.utf8.count == 64,
              hex.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else { return nil }
        self.hex = String(hex)
    }

    /// 「オブジェクトがない」を表す 0 だけの値
    public var isZero: Bool {
        hex.utf8.allSatisfy { $0 == 0x30 }
    }

    public var description: String { hex }
}

/// ファイルの種類（仕様 DF-17）
public enum FileKind: Sendable, Hashable {
    case regular
    case executable
    case symbolicLink
    case submodule
}

/// git のモード（8 進の値）
public struct FileMode: Sendable, Hashable, CustomStringConvertible {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// 8 進の文字列（「100644」など）。形の合わない値は nil
    public init?(octal: some StringProtocol) {
        guard !octal.isEmpty, octal.utf8.count <= 6, let value = UInt32(octal, radix: 8) else { return nil }
        rawValue = value
    }

    public static let none = FileMode(rawValue: 0)
    public static let regular = FileMode(rawValue: 0o100644)
    public static let executable = FileMode(rawValue: 0o100755)
    public static let symbolicLink = FileMode(rawValue: 0o120000)
    public static let submodule = FileMode(rawValue: 0o160000)
    public static let tree = FileMode(rawValue: 0o040000)

    /// 000000、ツリー、未知の値は nil
    public var kind: FileKind? {
        switch self {
        case .regular: .regular
        case .executable: .executable
        case .symbolicLink: .symbolicLink
        case .submodule: .submodule
        default: nil
        }
    }

    public var description: String {
        let digits = String(rawValue, radix: 8)
        return String(repeating: "0", count: max(0, 6 - digits.count)) + digits
    }
}

/// 変更の種類（status の XY、diff-tree の状態の文字）
public enum ChangeKind: Sendable, Hashable {
    case modified
    case typeChanged
    case added
    case deleted
    case renamed
    case copied
    case unmerged
}

/// サブモジュールの状態（porcelain v2 の `S<c><m><u>`）
public struct SubmoduleState: Sendable, Hashable {
    /// 記録したコミットと違うコミットを指している
    public var commitChanged: Bool
    /// 追跡しているファイルに変更がある
    public var hasTrackedChanges: Bool
    /// 追跡していないファイルがある
    public var hasUntrackedChanges: Bool

    public init(commitChanged: Bool, hasTrackedChanges: Bool, hasUntrackedChanges: Bool) {
        self.commitChanged = commitChanged
        self.hasTrackedChanges = hasTrackedChanges
        self.hasUntrackedChanges = hasUntrackedChanges
    }
}

/// 追跡しているファイルの変更（porcelain v2 の「1」と「2」）
public struct TrackedChange: Sendable, Hashable {
    public var path: RepoPath
    /// 名前変更とコピーの元
    public var originalPath: RepoPath?
    /// 名前変更とコピーの類似度（0〜100）
    public var similarity: Int?
    /// インデックスの変更（X）。nil は変更なし
    public var staged: ChangeKind?
    /// 作業ツリーの変更（Y）
    public var unstaged: ChangeKind?
    /// サブモジュールでなければ nil
    public var submodule: SubmoduleState?
    public var headMode: FileMode
    public var indexMode: FileMode
    public var worktreeMode: FileMode
    public var headID: ObjectID
    public var indexID: ObjectID

    public init(
        path: RepoPath, originalPath: RepoPath? = nil, similarity: Int? = nil,
        staged: ChangeKind?, unstaged: ChangeKind?, submodule: SubmoduleState? = nil,
        headMode: FileMode, indexMode: FileMode, worktreeMode: FileMode, headID: ObjectID, indexID: ObjectID
    ) {
        self.path = path
        self.originalPath = originalPath
        self.similarity = similarity
        self.staged = staged
        self.unstaged = unstaged
        self.submodule = submodule
        self.headMode = headMode
        self.indexMode = indexMode
        self.worktreeMode = worktreeMode
        self.headID = headID
        self.indexID = indexID
    }
}

/// 競合の種類（porcelain v2 の「u」の XY）
public enum ConflictKind: Sendable, Hashable, CaseIterable {
    /// DD
    case bothDeleted
    /// AU
    case addedByUs
    /// UD
    case deletedByThem
    /// UA
    case addedByThem
    /// DU
    case deletedByUs
    /// AA
    case bothAdded
    /// UU
    case bothModified
}

/// 競合しているファイル（porcelain v2 の「u」）
public struct Conflict: Sendable, Hashable {
    public var path: RepoPath
    public var kind: ConflictKind
    public var submodule: SubmoduleState?
    /// ステージ 1〜3（共通の祖先、自分、相手）のモード。ないステージは 000000
    public var stageModes: [FileMode]
    public var worktreeMode: FileMode
    /// ステージ 1〜3 のオブジェクト。ないステージは 0 だけの値
    public var stageIDs: [ObjectID]

    public init(
        path: RepoPath, kind: ConflictKind, submodule: SubmoduleState? = nil,
        stageModes: [FileMode], worktreeMode: FileMode, stageIDs: [ObjectID]
    ) {
        self.path = path
        self.kind = kind
        self.submodule = submodule
        self.stageModes = stageModes
        self.worktreeMode = worktreeMode
        self.stageIDs = stageIDs
    }
}

/// status の 1 項目
public enum StatusEntry: Sendable, Hashable {
    case tracked(TrackedChange)
    case conflict(Conflict)
    case untracked(RepoPath)
    case ignored(RepoPath)

    public var path: RepoPath {
        switch self {
        case .tracked(let change): change.path
        case .conflict(let conflict): conflict.path
        case .untracked(let path), .ignored(let path): path
        }
    }
}

/// 上流との差
public struct AheadBehind: Sendable, Hashable {
    public var ahead: Int
    public var behind: Int

    public init(ahead: Int, behind: Int) {
        self.ahead = ahead
        self.behind = behind
    }
}

/// ブランチの見出し（porcelain v2 の `# branch.*`）
public struct BranchStatus: Sendable, Hashable {
    public enum Head: Sendable, Hashable {
        case branch(String)
        case detached
    }

    public var head: Head
    /// 最初のコミットの前は nil
    public var commit: ObjectID?
    public var upstream: String?
    /// 上流がない、または上流が消えたときは nil
    public var aheadBehind: AheadBehind?

    public init(head: Head, commit: ObjectID?, upstream: String? = nil, aheadBehind: AheadBehind? = nil) {
        self.head = head
        self.commit = commit
        self.upstream = upstream
        self.aheadBehind = aheadBehind
    }

    /// 上流を設定しているが、その参照がない（git は差を出さない）
    public var upstreamGone: Bool {
        upstream != nil && aheadBehind == nil
    }
}

/// リポジトリの状態（仕様 GIT-01）
public struct RepositoryStatus: Sendable, Hashable {
    public var branch: BranchStatus
    /// 無視したディレクトリは、末尾が `/` の 1 項目になる（`--ignored=matching`）
    public var entries: [StatusEntry]
    /// 進行中の操作。porcelain の出力にないので、git ディレクトリのファイルで判定して足す（設計書 5.2）
    public var inProgressOperation: InProgressOperation?

    public init(branch: BranchStatus, entries: [StatusEntry], inProgressOperation: InProgressOperation? = nil) {
        self.branch = branch
        self.entries = entries
        self.inProgressOperation = inProgressOperation
    }
}

/// 進行中の操作（仕様 GIT-09）。判定は git ディレクトリのファイルで行う（`GitCLI`。設計書 5.2）
public enum InProgressOperation: Sendable, Hashable, CaseIterable {
    case merge
    case rebase
    case cherryPick
    case revert
}

/// インデックスの項目（ls-files -s）
public struct IndexEntry: Sendable, Hashable {
    public var mode: FileMode
    public var id: ObjectID
    /// 0 は通常、1〜3 は競合の共通の祖先、自分、相手
    public var stage: Int
    public var path: RepoPath

    public init(mode: FileMode, id: ObjectID, stage: Int, path: RepoPath) {
        self.mode = mode
        self.id = id
        self.stage = stage
        self.path = path
    }
}

/// 参照（for-each-ref）
public struct Ref: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case localBranch
        case remoteBranch
        case tag
        case other
    }

    /// 上流との関係
    public enum Tracking: Sendable, Hashable {
        case inSync
        case diverged(ahead: Int, behind: Int)
        case gone
    }

    /// refs/heads/main など
    public var name: String
    public var target: ObjectID
    /// 注釈つきタグが指すオブジェクト
    public var peeledTarget: ObjectID?
    /// 今の HEAD が指すブランチ
    public var isHead: Bool
    /// シンボリックな参照の行き先（refs/remotes/origin/HEAD など）
    public var symbolicTarget: String?
    public var upstream: String?
    /// 上流がなければ nil
    public var tracking: Tracking?

    public init(
        name: String, target: ObjectID, peeledTarget: ObjectID? = nil, isHead: Bool = false,
        symbolicTarget: String? = nil, upstream: String? = nil, tracking: Tracking? = nil
    ) {
        self.name = name
        self.target = target
        self.peeledTarget = peeledTarget
        self.isHead = isHead
        self.symbolicTarget = symbolicTarget
        self.upstream = upstream
        self.tracking = tracking
    }

    private static let prefixes: [(String, Kind)] = [
        ("refs/heads/", .localBranch), ("refs/remotes/", .remoteBranch), ("refs/tags/", .tag),
    ]

    public var kind: Kind {
        Self.prefixes.first { name.hasPrefix($0.0) }?.1 ?? .other
    }

    /// main、origin/main、v1.0。その他の参照は名前のまま
    public var shortName: String {
        guard let prefix = Self.prefixes.first(where: { name.hasPrefix($0.0) })?.0 else { return name }
        return String(name.dropFirst(prefix.count))
    }
}

/// ツリー同士の変更（diff-tree の raw 形式の 1 項目）
public struct TreeChange: Sendable, Hashable {
    public var kind: ChangeKind
    public var oldPath: RepoPath
    /// 名前変更とコピー以外は oldPath と同じ
    public var newPath: RepoPath
    public var oldMode: FileMode
    public var newMode: FileMode
    public var oldID: ObjectID
    public var newID: ObjectID
    public var similarity: Int?

    public init(
        kind: ChangeKind, oldPath: RepoPath, newPath: RepoPath, oldMode: FileMode, newMode: FileMode,
        oldID: ObjectID, newID: ObjectID, similarity: Int? = nil
    ) {
        self.kind = kind
        self.oldPath = oldPath
        self.newPath = newPath
        self.oldMode = oldMode
        self.newMode = newMode
        self.oldID = oldID
        self.newID = newID
        self.similarity = similarity
    }
}

/// Git LFS のポインタ（仕様 DF-17）
public struct LFSPointer: Sendable, Hashable {
    /// sha256 の 16 進（64 桁）
    public var oid: String
    /// 実体のバイト数
    public var size: Int

    public init(oid: String, size: Int) {
        self.oid = oid
        self.size = size
    }
}
