import Foundation

/// git の出力を読めなかった（設計書 5.2）
public struct GitParseError: Error, Sendable, Hashable, CustomStringConvertible {
    /// 読んでいた出力のコマンド（「status」など）
    public var command: String
    /// 問題の項目が始まる、出力の中のバイトの位置
    public var offset: Int
    public var reason: String

    public init(command: String, offset: Int, reason: String) {
        self.command = command
        self.offset = offset
        self.reason = reason
    }

    public var description: String { "\(command) の出力の \(offset) バイト目: \(reason)" }
}

/// git の機械可読な出力のパーサ（設計書 5.2、仕様 GIT-01、DF-17、NFR-14）。
///
/// どれも入力を最後まで読み、形の合わない入力では `GitParseError` を投げる（途中までの結果は返さない）。
public enum GitParser {
    // MARK: - status --porcelain=v2 -z --branch

    public static func status(_ data: Data) throws(GitParseError) -> RepositoryStatus {
        var reader = Reader(data, command: "status", terminator: 0)
        var head: BranchStatus.Head?
        var commit: ObjectID??
        var upstream: String?
        var aheadBehind: AheadBehind?
        var entries: [StatusEntry] = []

        while let record = try reader.next() {
            guard record.count >= 2, reader.bytes[record.lowerBound + 1] == space else {
                throw reader.error(at: record, "項目の形が違う")
            }
            switch reader.bytes[record.lowerBound] {
            case UInt8(ascii: "#"):
                let text = reader.string(record)
                if let value = text.removingPrefix("# branch.oid ") {
                    if value == "(initial)" {
                        commit = .some(nil)
                    } else if let id = ObjectID(hex: value) {
                        commit = id
                    } else {
                        throw reader.error(at: record, "コミットの ID が読めない")
                    }
                } else if let value = text.removingPrefix("# branch.head ") {
                    head = value == "(detached)" ? .detached : .branch(String(value))
                } else if let value = text.removingPrefix("# branch.upstream ") {
                    upstream = String(value)
                } else if let value = text.removingPrefix("# branch.ab ") {
                    let parts = value.split(separator: " ")
                    guard parts.count == 2, parts[0].first == "+", parts[1].first == "-",
                          let ahead = Int(parts[0].dropFirst()), let behind = Int(parts[1].dropFirst()),
                          ahead >= 0, behind >= 0
                    else { throw reader.error(at: record, "上流との差が読めない") }
                    aheadBehind = AheadBehind(ahead: ahead, behind: behind)
                }
                // 知らない見出しは読み飛ばす（設計書 5.2）

            case UInt8(ascii: "1"):
                let (fields, path) = try reader.fields(of: record, count: 8)
                let (staged, unstaged) = try reader.changeKinds(fields[1], record: record)
                entries.append(.tracked(TrackedChange(
                    path: RepoPath(bytes: reader.bytes[path]), staged: staged, unstaged: unstaged,
                    submodule: try reader.submodule(fields[2], record: record),
                    headMode: try reader.mode(fields[3], record: record),
                    indexMode: try reader.mode(fields[4], record: record),
                    worktreeMode: try reader.mode(fields[5], record: record),
                    headID: try reader.objectID(fields[6], record: record),
                    indexID: try reader.objectID(fields[7], record: record))))

            case UInt8(ascii: "2"):
                let (fields, path) = try reader.fields(of: record, count: 9)
                let (staged, unstaged) = try reader.changeKinds(fields[1], record: record)
                let score = fields[8]
                guard let letter = score.first, letter == "R" || letter == "C",
                      let similarity = Int(score.dropFirst()), (0...100).contains(similarity)
                else { throw reader.error(at: record, "名前変更の類似度が読めない") }
                guard let original = try reader.next(), !original.isEmpty else {
                    throw reader.error(at: record, "名前変更の元のパスがない")
                }
                entries.append(.tracked(TrackedChange(
                    path: RepoPath(bytes: reader.bytes[path]),
                    originalPath: RepoPath(bytes: reader.bytes[original]), similarity: similarity,
                    staged: staged, unstaged: unstaged,
                    submodule: try reader.submodule(fields[2], record: record),
                    headMode: try reader.mode(fields[3], record: record),
                    indexMode: try reader.mode(fields[4], record: record),
                    worktreeMode: try reader.mode(fields[5], record: record),
                    headID: try reader.objectID(fields[6], record: record),
                    indexID: try reader.objectID(fields[7], record: record))))

            case UInt8(ascii: "u"):
                let (fields, path) = try reader.fields(of: record, count: 10)
                guard let kind = conflictKinds[fields[1]] else {
                    throw reader.error(at: record, "競合の種類「\(fields[1])」が読めない")
                }
                entries.append(.conflict(Conflict(
                    path: RepoPath(bytes: reader.bytes[path]), kind: kind,
                    submodule: try reader.submodule(fields[2], record: record),
                    stageModes: [
                        try reader.mode(fields[3], record: record),
                        try reader.mode(fields[4], record: record),
                        try reader.mode(fields[5], record: record),
                    ],
                    worktreeMode: try reader.mode(fields[6], record: record),
                    stageIDs: [
                        try reader.objectID(fields[7], record: record),
                        try reader.objectID(fields[8], record: record),
                        try reader.objectID(fields[9], record: record),
                    ])))

            case UInt8(ascii: "?"), UInt8(ascii: "!"):
                let path = (record.lowerBound + 2)..<record.upperBound
                guard !path.isEmpty else { throw reader.error(at: record, "パスがない") }
                let repoPath = RepoPath(bytes: reader.bytes[path])
                entries.append(reader.bytes[record.lowerBound] == UInt8(ascii: "?")
                    ? .untracked(repoPath) : .ignored(repoPath))

            default:
                throw reader.error(at: record, "知らない種類の項目")
            }
        }

        guard let head, let commit else {
            throw GitParseError(command: "status", offset: 0, reason: "ブランチの見出しがない（--branch を付けていない）")
        }
        return RepositoryStatus(
            branch: BranchStatus(head: head, commit: commit, upstream: upstream, aheadBehind: aheadBehind),
            entries: entries)
    }

    private static let conflictKinds: [String: ConflictKind] = [
        "DD": .bothDeleted, "AU": .addedByUs, "UD": .deletedByThem, "UA": .addedByThem,
        "DU": .deletedByUs, "AA": .bothAdded, "UU": .bothModified,
    ]

    // MARK: - ls-files

    /// `ls-files -s -z`
    public static func indexEntries(_ data: Data) throws(GitParseError) -> [IndexEntry] {
        var reader = Reader(data, command: "ls-files -s", terminator: 0)
        var entries: [IndexEntry] = []
        while let record = try reader.next() {
            guard let tab = reader.bytes[record].firstIndex(of: UInt8(ascii: "\t")) else {
                throw reader.error(at: record, "タブがない")
            }
            let (fields, rest) = try reader.fields(of: record.lowerBound..<tab, count: 2)
            let stageText = reader.string(rest)
            guard let stage = Int(stageText), (0...3).contains(stage), stageText.count == 1 else {
                throw reader.error(at: record, "ステージ番号が読めない")
            }
            let path = (tab + 1)..<record.upperBound
            guard !path.isEmpty else { throw reader.error(at: record, "パスがない") }
            entries.append(IndexEntry(
                mode: try reader.mode(fields[0], record: record),
                id: try reader.objectID(fields[1], record: record),
                stage: stage, path: RepoPath(bytes: reader.bytes[path])))
        }
        return entries
    }

    /// `ls-files -z`
    public static func paths(_ data: Data) throws(GitParseError) -> [RepoPath] {
        var reader = Reader(data, command: "ls-files", terminator: 0)
        var paths: [RepoPath] = []
        while let record = try reader.next() {
            guard !record.isEmpty else { throw reader.error(at: record, "パスがない") }
            paths.append(RepoPath(bytes: reader.bytes[record]))
        }
        return paths
    }

    // MARK: - for-each-ref

    /// `for-each-ref` の `--format` に渡す値。1 項目は改行で区切られ、項目の中は NUL で区切る
    public static let refFormat =
        "%(refname)%00%(objectname)%00%(*objectname)%00%(HEAD)%00%(symref)%00%(upstream)%00%(upstream:track,nobracket)"

    public static func refs(_ data: Data) throws(GitParseError) -> [Ref] {
        var reader = Reader(data, command: "for-each-ref", terminator: UInt8(ascii: "\n"))
        var refs: [Ref] = []
        while let record = try reader.next() {
            let fields = reader.bytes[record].split(separator: 0, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            guard fields.count == 7 else { throw reader.error(at: record, "欄の数が違う") }
            guard !fields[0].isEmpty else { throw reader.error(at: record, "参照の名前がない") }
            let target = try reader.objectID(fields[1], record: record)
            let peeled = fields[2].isEmpty ? nil : try reader.objectID(fields[2], record: record)
            let isHead: Bool
            switch fields[3] {
            case "*": isHead = true
            case " ", "": isHead = false
            default: throw reader.error(at: record, "HEAD の印が読めない")
            }
            let upstream = fields[5].isEmpty ? nil : fields[5]
            refs.append(Ref(
                name: fields[0], target: target, peeledTarget: peeled, isHead: isHead,
                symbolicTarget: fields[4].isEmpty ? nil : fields[4], upstream: upstream,
                tracking: try tracking(fields[6], upstream: upstream, reader: reader, record: record)))
        }
        return refs
    }

    /// `%(upstream:track,nobracket)` の値（「ahead 2, behind 1」「gone」など）
    private static func tracking(
        _ text: String, upstream: String?, reader: Reader, record: Range<Int>
    ) throws(GitParseError) -> Ref.Tracking? {
        guard upstream != nil else {
            guard text.isEmpty else { throw reader.error(at: record, "上流がないのに上流との関係がある") }
            return nil
        }
        if text.isEmpty { return .inSync }
        if text == "gone" { return .gone }
        var ahead = 0, behind = 0
        for part in text.split(separator: ",") {
            let words = part.split(separator: " ")
            guard words.count == 2, let count = Int(words[1]), count >= 0 else {
                throw reader.error(at: record, "上流との関係「\(text)」が読めない")
            }
            switch words[0] {
            case "ahead": ahead = count
            case "behind": behind = count
            default: throw reader.error(at: record, "上流との関係「\(text)」が読めない")
            }
        }
        return .diverged(ahead: ahead, behind: behind)
    }

    // MARK: - diff-tree -r -z -M

    /// raw 形式（`:<旧モード> <新モード> <旧 ID> <新 ID> <状態>` の後にパス。名前変更とコピーはパスが 2 つ）
    public static func treeChanges(_ data: Data) throws(GitParseError) -> [TreeChange] {
        var reader = Reader(data, command: "diff-tree", terminator: 0)
        var changes: [TreeChange] = []
        while let header = try reader.next() {
            guard header.count > 1, reader.bytes[header.lowerBound] == UInt8(ascii: ":") else {
                throw reader.error(at: header, "raw 形式の見出しではない")
            }
            let fields = reader.string((header.lowerBound + 1)..<header.upperBound).split(separator: " ")
                .map(String.init)
            guard fields.count == 5, let letter = fields[4].first else {
                throw reader.error(at: header, "欄の数が違う")
            }
            let kind: ChangeKind
            switch letter {
            case "A": kind = .added
            case "C": kind = .copied
            case "D": kind = .deleted
            case "M": kind = .modified
            case "R": kind = .renamed
            case "T": kind = .typeChanged
            case "U": kind = .unmerged
            default: throw reader.error(at: header, "状態「\(fields[4])」が読めない")
            }
            let similarity: Int?
            if kind == .renamed || kind == .copied {
                guard let value = Int(fields[4].dropFirst()), (0...100).contains(value) else {
                    throw reader.error(at: header, "類似度が読めない")
                }
                similarity = value
            } else {
                guard fields[4].count == 1 || Int(fields[4].dropFirst()) != nil else {
                    throw reader.error(at: header, "状態「\(fields[4])」が読めない")
                }
                similarity = nil
            }
            guard let first = try reader.next(), !first.isEmpty else {
                throw reader.error(at: header, "パスがない")
            }
            let oldPath = RepoPath(bytes: reader.bytes[first])
            var newPath = oldPath
            if similarity != nil {
                guard let second = try reader.next(), !second.isEmpty else {
                    throw reader.error(at: header, "名前変更の先のパスがない")
                }
                newPath = RepoPath(bytes: reader.bytes[second])
            }
            changes.append(TreeChange(
                kind: kind, oldPath: oldPath, newPath: newPath,
                oldMode: try reader.mode(fields[0], record: header),
                newMode: try reader.mode(fields[1], record: header),
                oldID: try reader.objectID(fields[2], record: header),
                newID: try reader.objectID(fields[3], record: header),
                similarity: similarity))
        }
        return changes
    }

    // MARK: - LFS

    /// 内容が Git LFS のポインタなら、その中身（LFS の仕様の文書。設計書 5.2）
    public static func lfsPointer(_ content: some Collection<UInt8>) -> LFSPointer? {
        guard content.count < 1024 else { return nil }
        let bytes = Array(content)
        guard bytes.last == UInt8(ascii: "\n"), let text = String(validating: bytes, as: UTF8.self) else { return nil }
        let lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "version https://git-lfs.github.com/spec/v1" else { return nil }
        var oid: String?
        var size: Int?
        for line in lines.dropFirst() {
            if let value = line.removingPrefix("oid sha256:") {
                guard value.count == 64,
                      value.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
                else { return nil }
                oid = String(value)
            } else if let value = line.removingPrefix("size ") {
                guard !value.isEmpty, value.allSatisfy(\.isASCII), let number = Int(value), number >= 0 else {
                    return nil
                }
                size = number
            } else if !line.contains(" ") {
                return nil
            }
        }
        guard let oid, let size else { return nil }
        return LFSPointer(oid: oid, size: size)
    }

    private static let space = UInt8(ascii: " ")

    // MARK: - 読み取りの道具

    /// 区切りの文字で終わる項目を順に読む
    private struct Reader {
        let bytes: [UInt8]
        let command: String
        let terminator: UInt8
        var position = 0

        init(_ data: Data, command: String, terminator: UInt8) {
            bytes = [UInt8](data)
            self.command = command
            self.terminator = terminator
        }

        /// 次の項目の範囲（区切りを含まない）。終わりなら nil
        mutating func next() throws(GitParseError) -> Range<Int>? {
            guard position < bytes.count else { return nil }
            guard let end = bytes[position...].firstIndex(of: terminator) else {
                throw GitParseError(command: command, offset: position, reason: "項目が区切りで終わっていない（出力が途中で切れた）")
            }
            defer { position = end + 1 }
            return position..<end
        }

        func error(at record: Range<Int>, _ reason: String) -> GitParseError {
            GitParseError(command: command, offset: record.lowerBound, reason: reason)
        }

        func string(_ range: Range<Int>) -> String {
            String(decoding: bytes[range], as: UTF8.self)
        }

        /// 先頭から空白で区切った `count` 個の欄と、残り（パス。空白を含みうる）
        func fields(of record: Range<Int>, count: Int) throws(GitParseError) -> ([String], Range<Int>) {
            var fields: [String] = []
            fields.reserveCapacity(count)
            var start = record.lowerBound
            for _ in 0..<count {
                guard let space = bytes[start..<record.upperBound].firstIndex(of: GitParser.space) else {
                    throw error(at: record, "欄の数が足りない")
                }
                fields.append(string(start..<space))
                start = space + 1
            }
            let rest = start..<record.upperBound
            guard !rest.isEmpty else { throw error(at: record, "最後の欄がない") }
            return (fields, rest)
        }

        func mode(_ text: String, record: Range<Int>) throws(GitParseError) -> FileMode {
            guard let mode = FileMode(octal: text) else { throw error(at: record, "モード「\(text)」が読めない") }
            return mode
        }

        func objectID(_ text: String, record: Range<Int>) throws(GitParseError) -> ObjectID {
            guard let id = ObjectID(hex: text) else { throw error(at: record, "オブジェクト ID「\(text)」が読めない") }
            return id
        }

        /// XY
        func changeKinds(_ text: String, record: Range<Int>) throws(GitParseError) -> (ChangeKind?, ChangeKind?) {
            let letters = Array(text)
            guard letters.count == 2 else { throw error(at: record, "XY「\(text)」が読めない") }
            func kind(_ letter: Character) throws(GitParseError) -> ChangeKind? {
                switch letter {
                case ".": return nil
                case "M": return .modified
                case "T": return .typeChanged
                case "A": return .added
                case "D": return .deleted
                case "R": return .renamed
                case "C": return .copied
                case "U": return .unmerged
                default: throw error(at: record, "XY「\(text)」が読めない")
                }
            }
            return (try kind(letters[0]), try kind(letters[1]))
        }

        /// `N...` か `S<c><m><u>`
        func submodule(_ text: String, record: Range<Int>) throws(GitParseError) -> SubmoduleState? {
            let letters = Array(text)
            guard letters.count == 4 else { throw error(at: record, "サブモジュールの欄「\(text)」が読めない") }
            if letters == ["N", ".", ".", "."] { return nil }
            guard letters[0] == "S", "C.".contains(letters[1]), "M.".contains(letters[2]), "U.".contains(letters[3])
            else { throw error(at: record, "サブモジュールの欄「\(text)」が読めない") }
            return SubmoduleState(
                commitChanged: letters[1] == "C", hasTrackedChanges: letters[2] == "M",
                hasUntrackedChanges: letters[3] == "U")
        }
    }
}

private extension StringProtocol {
    /// 先頭が `prefix` なら、それを除いた残り
    func removingPrefix(_ prefix: String) -> SubSequence? {
        hasPrefix(prefix) ? self[index(startIndex, offsetBy: prefix.count)...] : nil
    }
}
