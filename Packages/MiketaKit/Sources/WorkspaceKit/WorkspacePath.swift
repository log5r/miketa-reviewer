/// ワークスペースのルートからの相対パス（設計 3.5）。
///
/// 区切りは `/` で、ルートは要素を持たない。シンボリックリンクは解決しない（論理的なパス）。
/// 等しさは要素の `String` の等しさに従うので、NFC と NFD の同じ名前は等しく、大文字小文字は区別する。
/// 保存するときは相対パスの文字列（`description`）にする。
public struct WorkspacePath: Hashable, Sendable, CustomStringConvertible {
    /// ワークスペースのルート
    public static let root = WorkspacePath(validatedComponents: [])

    /// 要素の並び。ルートでは空
    public let components: [String]

    /// 相対パスの文字列から作る。空文字列はルートになる。
    /// 空の要素、`.`、`..`、先頭や末尾の `/`、NUL を含むものは nil を返す。
    public init?(_ relativePath: String) {
        if relativePath.isEmpty {
            self = .root
            return
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(Self.isValidComponent) else { return nil }
        components = parts
    }

    private init(validatedComponents: [String]) {
        components = validatedComponents
    }

    /// 要素の並びから作る。不正な要素があれば nil を返す。
    public init?(components: [String]) {
        guard components.allSatisfy(Self.isValidComponent) else { return nil }
        self.components = components
    }

    /// 1 つの要素として使える名前か（空でなく、`.` と `..` でなく、`/` と NUL を含まない）
    public static func isValidComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// ルートか
    public var isRoot: Bool { components.isEmpty }

    /// 最後の要素。ルートでは空
    public var name: String { components.last ?? "" }

    /// 親のパス。ルートでは nil
    public var parent: WorkspacePath? {
        isRoot ? nil : WorkspacePath(validatedComponents: Array(components.dropLast()))
    }

    /// 1 要素を足したパス。`name` は `/` を含まない 1 要素でなければならない。
    public func appending(_ name: String) -> WorkspacePath {
        precondition(Self.isValidComponent(name), "WorkspacePath の要素として使えない名前")
        return WorkspacePath(validatedComponents: components + [name])
    }

    /// `ancestor` の配下か。要素単位で比べ、自分自身は含まない。
    public func isDescendant(of ancestor: WorkspacePath) -> Bool {
        components.count > ancestor.components.count
            && zip(components, ancestor.components).allSatisfy { $0 == $1 }
    }

    /// 自分自身か、`ancestor` の配下か。
    public func isSelfOrDescendant(of ancestor: WorkspacePath) -> Bool {
        self == ancestor || isDescendant(of: ancestor)
    }

    /// ルートから自分自身までの祖先（ルートと自分自身を含む）を、ルートから順に返す。
    public var selfAndAncestors: [WorkspacePath] {
        (0...components.count).map { WorkspacePath(validatedComponents: Array(components.prefix($0))) }
    }

    /// `prefix` の部分を `replacement` に置き換えたパス。`self` が `prefix` 自身か配下でなければ nil。
    public func replacingPrefix(_ prefix: WorkspacePath, with replacement: WorkspacePath) -> WorkspacePath? {
        guard isSelfOrDescendant(of: prefix) else { return nil }
        return WorkspacePath(validatedComponents: replacement.components + components.dropFirst(prefix.components.count))
    }

    /// `/` 区切りの相対パス。ルートでは空文字列
    public var description: String { components.joined(separator: "/") }
}

extension WorkspacePath: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let path = WorkspacePath(string) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "不正な相対パス")
        }
        self = path
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
