/// git の版（設計書 4.4 の版の検査、仕様 SET-05）
public struct GitVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// `GitCLI` が使う git の最低版。`rev-parse --path-format` と `ls-files --deduplicate` が入った版。
    /// 使うオプションを足すときは見直す
    public static let minimum = GitVersion(major: 2, minor: 31)

    /// `git --version` の行を読む。
    ///
    /// `git version 2.54.0 (Apple Git-157)`、`git version 2.45.2.windows.1`、`git version 2.31.0.rc1` など。
    /// `git version ` の後の、ドットで区切った先頭の数字（2 つか 3 つ）を読む。読めなければ nil
    public init?(versionLine: String) {
        let prefix = "git version "
        guard versionLine.hasPrefix(prefix) else { return nil }
        let word = versionLine.dropFirst(prefix.count).prefix { !$0.isWhitespace }
        var numbers: [Int] = []
        for component in word.split(separator: ".", omittingEmptySubsequences: false).prefix(3) {
            guard !component.isEmpty, component.allSatisfy(\.isASCII), let number = Int(component) else { break }
            numbers.append(number)
        }
        guard numbers.count >= 2 else { return nil }
        self.init(major: numbers[0], minor: numbers[1], patch: numbers.count > 2 ? numbers[2] : 0)
    }

    public static func < (lhs: GitVersion, rhs: GitVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }
}
