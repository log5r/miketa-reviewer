import Foundation

/// 会話の中のファイルの参照の行き先（AG-12、設計 6.5）。AgentKit の `FileReference`（送る本文に添える参照）とは別のもの。ワークスペースの中のファイルと、分かるときは行と桁（どちらも 1 始まり）
public struct FileLocation: Sendable, Hashable {
    public var path: WorkspacePath
    public var line: Int?
    public var column: Int?

    public init(path: WorkspacePath, line: Int? = nil, column: Int? = nil) {
        self.path = path
        self.line = line
        self.column = column
    }
}

/// 本文の中で見つけた参照。範囲は UTF-16（`NSAttributedString` の範囲）
public struct FileLocationMatch: Sendable, Hashable {
    public var range: NSRange
    public var location: FileLocation

    public init(range: NSRange, location: FileLocation) {
        self.range = range
        self.location = location
    }
}

/// 会話の本文とツール呼び出しの場所から、ファイルの参照を読む（AG-12、計画 3 の T65）。
///
/// パスは、絶対パス、`~/` で始まるパス、ワークスペースのルート（エージェントの作業ディレクトリ）からの相対パスを受ける。
/// ワークスペースの外を指すものは参照にしない（計画 3 の M15）。ファイルがあるかどうかは見ない（使う側が確かめる）。
public struct FileLocationResolver: Sendable {
    public let rootURL: URL
    /// ルートの絶対パス（標準化したものと、シンボリックリンクを解決したもの）。末尾に `/` を付ける
    private let rootPrefixes: [String]

    public init(rootURL: URL) {
        self.rootURL = rootURL
        let standardized = rootURL.standardizedFileURL.path(percentEncoded: false)
        let resolved = rootURL.resolvingSymlinksInPath().standardizedFileURL.path(percentEncoded: false)
        rootPrefixes = Array(Set([standardized, resolved])).map { $0.hasSuffix("/") ? $0 : $0 + "/" }
    }

    // MARK: - パス

    /// 絶対パス `path` がワークスペースのルートか（標準化したものと、シンボリックリンクを解決したもので比べる）
    public func isRoot(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let url = URL(fileURLWithPath: path)
        return [url.standardizedFileURL, url.resolvingSymlinksInPath().standardizedFileURL].contains { candidate in
            let string = candidate.path(percentEncoded: false)
            return rootPrefixes.contains(string.hasSuffix("/") ? string : string + "/")
        }
    }

    /// パスの文字列をワークスペースのパスにする。ワークスペースの外、ルートそのもの、空なら nil
    public func workspacePath(for path: String) -> WorkspacePath? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        let absolute: String
        if path.hasPrefix("~/") {
            absolute = URL.homeDirectory.path(percentEncoded: false) + "/" + path.dropFirst(2)
        } else if path.hasPrefix("/") {
            absolute = path
        } else {
            absolute = rootURL.path(percentEncoded: false) + "/" + path
        }
        let standardized = URL(fileURLWithPath: absolute).standardizedFileURL.path(percentEncoded: false)
        for prefix in rootPrefixes where standardized.hasPrefix(prefix) {
            let relative = String(standardized.dropFirst(prefix.count))
            guard !relative.isEmpty, let workspacePath = WorkspacePath(relative) else { return nil }
            return workspacePath
        }
        return nil
    }

    /// ツール呼び出しの場所を参照にする。ワークスペースの外なら nil
    public func location(path: String, line: Int? = nil, column: Int? = nil) -> FileLocation? {
        workspacePath(for: path).map { FileLocation(path: $0, line: line.flatMap(Self.positive), column: column.flatMap(Self.positive)) }
    }

    // MARK: - リンク

    /// 参照のリンクの URL（ファイルの URL。行と桁は `#L12`、`#L12C3` の形の断片）
    public func linkURL(for reference: FileLocation) -> URL {
        var url = rootURL.appending(path: reference.path.description, directoryHint: .notDirectory)
        if let line = reference.line {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.fragment = reference.column.map { "L\(line)C\($0)" } ?? "L\(line)"
            url = components?.url ?? url
        }
        return url
    }

    /// リンクの行き先（Markdown のリンク、`linkURL(for:)` で作ったもの）を参照にする。
    /// ファイルの URL と、スキームのない相対・絶対パスを受ける。パスの末尾の `:12`、`:12:3` と、断片の `L12`、`L12C3`、
    /// `L12-L20` を行と桁にする。ほかのスキーム（`https` など）とワークスペースの外は nil
    public func location(fromLink url: URL) -> FileLocation? {
        if let scheme = url.scheme, scheme != "file" {
            return location(fromSchemeLikePath: url.absoluteString, scheme: scheme)
        }
        var path = url.path(percentEncoded: false)
        var line: Int?
        var column: Int?
        if let fragment = url.fragment(percentEncoded: false), let position = Self.fragmentPosition(fragment) {
            (line, column) = position
        } else if let match = Self.trailingPosition.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
                  let pathRange = Range(match.range(at: 1), in: path) {
            line = Self.integer(in: path, match.range(at: 2))
            column = Self.integer(in: path, match.range(at: 3))
            path = String(path[pathRange])
        }
        return location(path: path, line: line, column: column)
    }

    /// `[a](main.swift:12)` の行き先は、Foundation が `main.swift` をスキームとみなす。スキームが拡張子を持つ名前で、
    /// その後が行番号（と桁、行の範囲）だけなら、ルートのファイルと行として読む。ほかのスキーム（`https`、`tel` など）は nil
    private func location(fromSchemeLikePath string: String, scheme: String) -> FileLocation? {
        guard scheme.contains("."), !scheme.hasPrefix("."), !scheme.hasSuffix("."),
              let match = Self.trailingPosition.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              let pathRange = Range(match.range(at: 1), in: string), string[pathRange] == scheme else { return nil }
        return location(
            path: scheme, line: Self.integer(in: string, match.range(at: 2)), column: Self.integer(in: string, match.range(at: 3))
        )
    }

    // MARK: - 本文

    /// 本文の中の参照（`path:line`、`path:line:col`、`path:line-line`、`path#L12`、行番号なしのパス）を探す。
    /// パスに `/` も拡張子もなく、行番号もないものは参照にしない。ワークスペースの外を指すものも除く
    public func locations(in text: String) -> [FileLocationMatch] {
        let string = text as NSString
        return Self.pattern.matches(in: text, range: NSRange(location: 0, length: string.length)).compactMap { match in
            let path = string.substring(with: match.range(at: 1))
            let line = Self.integer(in: text, match.range(at: 2)) ?? Self.integer(in: text, match.range(at: 4))
            let column = Self.integer(in: text, match.range(at: 3)) ?? Self.integer(in: text, match.range(at: 5))
            guard line != nil || path.contains("/") || Self.hasExtension(path),
                  let reference = location(path: path, line: line, column: column)
            else { return nil }
            return FileLocationMatch(range: match.range, location: reference)
        }
    }

    // MARK: - 字句

    /// パスの 1 要素。先頭の `.`（隠しファイル）を許し、`.` は語の間にだけ置く（文末の `.` を含めない）
    private static let segment = #"\.?[\w@+\-]+(?:\.[\w@+\-]+)*"#
    /// パスと、続く行と桁。前後がパスの文字なら参照にしない（URL の途中、長い語の一部）
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![\w/.:~@#\-])((?:~/|\.{1,2}/|/)?(?:"# + segment + #"/)*"# + segment + #")"#
            + #"(?::(\d+)(?::(\d+)|-\d+)?|#L(\d+)(?:C(\d+))?(?:-L?\d+)?)?"#
            + #"(?![\w/@+\-]|\.[\w])"#
    )
    /// パスの末尾の `:12`、`:12:3`、`:12-20`
    private static let trailingPosition = try! NSRegularExpression(pattern: #"^(.+?):(\d+)(?::(\d+)|-\d+)?$"#)
    /// 断片の `L12`、`L12C3`、`L12-L20`、`L12-20`
    private static let fragmentPattern = try! NSRegularExpression(pattern: #"^L(\d+)(?:C(\d+))?(?:-L?\d+)?$"#)

    private static func fragmentPosition(_ fragment: String) -> (Int?, Int?)? {
        guard let match = fragmentPattern.firstMatch(in: fragment, range: NSRange(fragment.startIndex..., in: fragment)) else { return nil }
        return (integer(in: fragment, match.range(at: 1)), integer(in: fragment, match.range(at: 2)))
    }

    /// 最後の要素に、文字で始まる拡張子があるか（`a.swift` は真、`v1.2` と `README` は偽）
    private static func hasExtension(_ path: String) -> Bool {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return name[name.index(after: dot)...].first?.isLetter == true
    }

    private static func integer(in text: String, _ range: NSRange) -> Int? {
        guard range.location != NSNotFound, let range = Range(range, in: text) else { return nil }
        return Int(text[range]).flatMap(positive)
    }

    private static func positive(_ value: Int) -> Int? {
        value > 0 ? value : nil
    }
}
