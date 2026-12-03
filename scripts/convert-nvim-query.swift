// nvim-treesitter のクエリを、SyntaxKit が評価できる形に直す（設計書 1.1、8.3。仕様 10.6）。
//
// 使い方: swift scripts/convert-nvim-query.swift <queries-root> <lang> <file> <label>
//   <queries-root>/<lang>/<file> を読み、`; inherits:` で継承するクエリを前に連ねて 1 つにし、標準出力に書く。
//   <label> は出力の先頭の注記に書く取り込み元（例: "nvim-treesitter d3b7292…"）。
//   直せない書き方を見つけたら、標準エラーに書いて 1 で終わる。
//   scripts/update-grammars.sh が呼ぶ。同じ入力からは同じ出力になる。
//
// 直し方:
//   - `#lua-match?`、`#not-lua-match?` は、Lua のパターンを正規表現（ICU）に直して `#match?`、`#not-match?` にする。
//     `#match?`、`#not-match?`、`#vim-match?` は Vim の正規表現なので、ICU と同じ意味になる書き方だけを通す。
//   - `#eq?`、`#not-eq?`、`#any-of?`、`#not-any-of?` は、文字列と比べるものだけをそのまま残す。
//   - 指示（`#set!`、`#offset!` など、`!` で終わるもの）は外す。`#set! priority N` は外したうえで、
//     同じ範囲のキャプチャの勝ち負けが変わらないよう、パターンを優先度の順（低いものが前）に並べ直す
//     （SyntaxKit は、同じ範囲では後のパターンが勝つ。`.lastPatternWins`）。
//   - 否定の構造の述語（`#not-has-parent?`、`#not-has-ancestor?`、`#not-kind-eq?`）は外し、そのパターンを
//     優先度 99.5 として前へ回す（同じノードを塗るほかのパターンに負けるようにする）。
//   - 評価できないそのほかの述語（`#has-ancestor?`、`#has-parent?`、`#contains?` など）を持つパターンは落とす。
//   - nvim の綴りの検査のキャプチャ（`@spell`、`@nospell`）は外す。キャプチャが `_` で始まるものだけになった
//     パターンは落とす。
import Foundation

struct ConversionError: Error, CustomStringConvertible {
    var description: String
}

// MARK: - 字句

enum TokenKind {
    case open(Character)   // ( か [
    case close(Character)  // ) か ]
    case string(String)    // 中身（エスケープを解いたもの）
    case atom(String)
    case comment
    case space
}

struct Token {
    var kind: TokenKind
    var range: Range<Int>  // 元の文字列での位置（Character の添字）
}

func tokenize(_ text: [Character]) throws -> [Token] {
    var tokens: [Token] = []
    var index = 0
    while index < text.count {
        let start = index
        let character = text[index]
        if character == ";" {
            while index < text.count, text[index] != "\n" { index += 1 }
            tokens.append(Token(kind: .comment, range: start..<index))
        } else if character.isWhitespace {
            while index < text.count, text[index].isWhitespace { index += 1 }
            tokens.append(Token(kind: .space, range: start..<index))
        } else if character == "(" || character == "[" {
            index += 1
            tokens.append(Token(kind: .open(character), range: start..<index))
        } else if character == ")" || character == "]" {
            index += 1
            tokens.append(Token(kind: .close(character), range: start..<index))
        } else if character == "\"" {
            index += 1
            var value = ""
            while true {
                guard index < text.count else { throw ConversionError(description: "unterminated string") }
                let next = text[index]
                if next == "\"" {
                    index += 1
                    break
                }
                if next == "\\" {
                    guard index + 1 < text.count else { throw ConversionError(description: "bad escape") }
                    switch text[index + 1] {
                    case "n": value.append("\n")
                    case "t": value.append("\t")
                    case "r": value.append("\r")
                    case "0": value.append("\0")
                    default: value.append(text[index + 1])
                    }
                    index += 2
                } else {
                    value.append(next)
                    index += 1
                }
            }
            tokens.append(Token(kind: .string(value), range: start..<index))
        } else {
            while index < text.count {
                let next = text[index]
                if next.isWhitespace || "()[]\";".contains(next) { break }
                index += 1
            }
            tokens.append(Token(kind: .atom(String(text[start..<index])), range: start..<index))
        }
    }
    return tokens
}

/// クエリの文字列の書き方に戻す
func quoted(_ value: String) -> String {
    var result = "\""
    for character in value {
        switch character {
        case "\\": result += "\\\\"
        case "\"": result += "\\\""
        case "\n": result += "\\n"
        case "\t": result += "\\t"
        case "\r": result += "\\r"
        default: result.append(character)
        }
    }
    return result + "\""
}

// MARK: - パターン

struct Predicate {
    var name: String           // 先頭の # を除いた名前（"lua-match?" など）
    var arguments: [TokenKind] // .atom（@capture）と .string
    var range: Range<Int>      // ( から ) まで
}

struct Pattern {
    var file: String
    var line: Int
    var range: Range<Int>         // 前の空白と注記を含まない、パターンそのもの
    var leading: Range<Int>       // パターンの前の空白と注記
    var predicates: [Predicate]
    var captures: [(name: String, range: Range<Int>)]
}

func parsePatterns(_ text: [Character], file: String) throws -> [Pattern] {
    let tokens = try tokenize(text)
    var patterns: [Pattern] = []
    var index = 0
    var leadingStart = 0

    func lineNumber(_ offset: Int) -> Int {
        text[0..<offset].filter { $0 == "\n" }.count + 1
    }

    while index < tokens.count {
        let token = tokens[index]
        switch token.kind {
        case .space, .comment:
            index += 1
            continue
        case .close:
            throw ConversionError(description: "\(file):\(lineNumber(token.range.lowerBound)): unbalanced bracket")
        default:
            break
        }
        // パターンの始まり: グループ、文字列、ワイルドカードなど。続くキャプチャと量指定子までを 1 つにする
        let start = token.range.lowerBound
        var predicates: [Predicate] = []
        var captures: [(String, Range<Int>)] = []
        var end = token.range.upperBound
        if case .open = token.kind {
            var depth = 0
            var stack: [(open: Int, isPredicate: Bool)] = []
            repeat {
                let current = tokens[index]
                switch current.kind {
                case .open:
                    depth += 1
                    var next = index + 1
                    while next < tokens.count, case .space = tokens[next].kind { next += 1 }
                    var isPredicate = false
                    if case .open("(") = current.kind, next < tokens.count, case .atom(let name) = tokens[next].kind,
                       name.hasPrefix("#") {
                        isPredicate = true
                    }
                    stack.append((index, isPredicate))
                case .close:
                    depth -= 1
                    let opened = stack.removeLast()
                    if opened.isPredicate {
                        let inner = tokens[(opened.open + 1)..<index].filter {
                            if case .space = $0.kind { return false }
                            if case .comment = $0.kind { return false }
                            return true
                        }
                        guard case .atom(let name) = inner.first!.kind else { fatalError() }
                        predicates.append(Predicate(
                            name: String(name.dropFirst()),
                            arguments: inner.dropFirst().map(\.kind),
                            range: tokens[opened.open].range.lowerBound..<current.range.upperBound
                        ))
                    }
                case .atom(let name) where name.hasPrefix("@"):
                    if !stack.contains(where: \.isPredicate) {
                        captures.append((String(name.dropFirst()), current.range))
                    }
                default:
                    break
                }
                end = current.range.upperBound
                index += 1
            } while depth > 0 && index < tokens.count
            guard depth == 0 else {
                throw ConversionError(description: "\(file):\(lineNumber(start)): unbalanced bracket")
            }
        } else {
            index += 1
        }
        // 続くキャプチャと量指定子
        while index < tokens.count {
            var next = index
            while next < tokens.count, case .space = tokens[next].kind { next += 1 }
            guard next < tokens.count, case .atom(let name) = tokens[next].kind else { break }
            if name.hasPrefix("@") {
                captures.append((String(name.dropFirst()), tokens[next].range))
            } else if !["*", "+", "?"].contains(name) {
                break
            }
            end = tokens[next].range.upperBound
            index = next + 1
        }
        patterns.append(Pattern(
            file: file, line: lineNumber(start), range: start..<end, leading: leadingStart..<start,
            predicates: predicates, captures: captures.map { (name: $0.0, range: $0.1) }
        ))
        leadingStart = end
    }
    return patterns
}

// MARK: - 正規表現

/// Lua のパターンを正規表現（ICU）に直す
func regex(fromLuaPattern pattern: String) throws -> String {
    let characters = Array(pattern)
    var result = ""
    var index = 0

    func luaClass(_ letter: Character, inSet: Bool) throws -> String {
        let ranges: String
        switch letter.lowercased() {
        case "a": ranges = "A-Za-z"
        case "d": ranges = "0-9"
        case "l": ranges = "a-z"
        case "u": ranges = "A-Z"
        case "w": ranges = "A-Za-z0-9"
        case "x": ranges = "A-Fa-f0-9"
        case "s": ranges = "\\s"
        default: throw ConversionError(description: "unsupported Lua class %\(letter) in \(pattern)")
        }
        if letter.isUppercase {
            guard !inSet else { throw ConversionError(description: "unsupported %\(letter) in a set in \(pattern)") }
            return "[^\(ranges)]"
        }
        return inSet ? ranges : (ranges == "\\s" ? ranges : "[\(ranges)]")
    }

    func escapedLiteral(_ character: Character) -> String {
        "\\^$.|?*+()[]{}".contains(character) ? "\\\(character)" : String(character)
    }

    while index < characters.count {
        let character = characters[index]
        switch character {
        case "%":
            guard index + 1 < characters.count else { throw ConversionError(description: "bad % in \(pattern)") }
            let next = characters[index + 1]
            if next.isLetter {
                result += try luaClass(next, inSet: false)
            } else if next.isNumber {
                throw ConversionError(description: "unsupported back reference in \(pattern)")
            } else {
                result += escapedLiteral(next)
            }
            index += 2
        case "[":
            index += 1
            var set = "["
            if index < characters.count, characters[index] == "^" {
                set += "^"
                index += 1
            }
            var first = true
            while true {
                guard index < characters.count else { throw ConversionError(description: "unterminated set in \(pattern)") }
                let member = characters[index]
                if member == "]" && !first { break }
                if member == "%" {
                    guard index + 1 < characters.count else { throw ConversionError(description: "bad % in \(pattern)") }
                    let next = characters[index + 1]
                    set += next.isLetter ? try luaClass(next, inSet: true) : "\\\(next)"
                    index += 2
                } else {
                    // ICU の集合で意味を持つ文字は逃がす（範囲の - はそのまま）
                    set += "[]\\&".contains(member) ? "\\\(member)" : String(member)
                    index += 1
                }
                first = false
            }
            result += set + "]"
            index += 1
        case "^":
            result += index == 0 ? "^" : "\\^"
            index += 1
        case "$":
            result += index == characters.count - 1 ? "$" : "\\$"
            index += 1
        case "-":
            // 最短の 0 回以上の繰り返し
            result += "*?"
            index += 1
        case ".", "*", "+", "?", "(", ")":
            result.append(character)
            index += 1
        default:
            result += escapedLiteral(character)
            index += 1
        }
    }
    return result
}

/// Vim の正規表現（magic）のうち、ICU と同じ意味になる書き方だけを通す
func regex(fromVimPattern pattern: String) throws -> String {
    let characters = Array(pattern)
    var index = 0
    while index < characters.count {
        let character = characters[index]
        if character == "\\" {
            guard index + 1 < characters.count, "dswDSW.\\[]^$*/".contains(characters[index + 1]) else {
                throw ConversionError(description: "unsupported Vim escape in \(pattern)")
            }
            index += 2
            continue
        }
        // magic では文字どおりで、ICU では意味を持つ文字
        if "+?|(){}".contains(character) {
            throw ConversionError(description: "ambiguous Vim pattern \(pattern)")
        }
        index += 1
    }
    return pattern
}

// MARK: - 変換

struct Converted {
    var text: String
    var priority: Double
}

let structuralNegations: Set<String> = ["not-has-parent?", "not-has-ancestor?", "not-kind-eq?"]
let keptPredicates: Set<String> = ["eq?", "not-eq?", "any-of?", "not-any-of?"]
let removedCaptures: Set<String> = ["spell", "nospell"]

/// 1 つのパターンを直す。落とすときは nil と理由
func convert(_ pattern: Pattern, in text: [Character]) throws -> (Converted?, dropReason: String?) {
    var replacements: [(range: Range<Int>, text: String)] = []
    var priority = 100.0
    var demoted = false

    func location() -> String { "\(pattern.file):\(pattern.line)" }

    for predicate in pattern.predicates {
        let name = predicate.name
        if name.hasSuffix("!") {
            if name == "set!", predicate.arguments.count == 2, case .atom("priority") = predicate.arguments[0] {
                let value: String
                switch predicate.arguments[1] {
                case .atom(let atom): value = atom
                case .string(let string): value = string
                default: throw ConversionError(description: "\(location()): bad priority")
                }
                guard let number = Double(value) else { throw ConversionError(description: "\(location()): bad priority") }
                priority = number
            }
            replacements.append((predicate.range, ""))
            continue
        }
        let captureArguments = predicate.arguments.filter {
            if case .atom(let atom) = $0 { return atom.hasPrefix("@") }
            return false
        }
        let stringArguments = predicate.arguments.compactMap { argument -> String? in
            if case .string(let string) = argument { return string }
            return nil
        }
        switch name {
        case _ where keptPredicates.contains(name):
            guard captureArguments.count == 1, !stringArguments.isEmpty,
                  stringArguments.count + 1 == predicate.arguments.count
            else {
                return (nil, "#\(name)（キャプチャどうしの比較）")
            }
        case "lua-match?", "not-lua-match?", "match?", "not-match?", "vim-match?", "not-vim-match?":
            guard captureArguments.count == 1, stringArguments.count == 1, predicate.arguments.count == 2,
                  case .atom(let capture) = captureArguments[0]
            else {
                throw ConversionError(description: "\(location()): bad #\(name)")
            }
            let converted = name.contains("lua-")
                ? try regex(fromLuaPattern: stringArguments[0])
                : try regex(fromVimPattern: stringArguments[0])
            let newName = name.hasPrefix("not-") ? "not-match?" : "match?"
            replacements.append((predicate.range, "(#\(newName) \(capture) \(quoted(converted)))"))
        case _ where structuralNegations.contains(name):
            demoted = true
            replacements.append((predicate.range, ""))
        default:
            return (nil, "#\(name)（評価できない述語）")
        }
    }
    for capture in pattern.captures where removedCaptures.contains(capture.name) {
        replacements.append((capture.range, ""))
    }
    let remaining = pattern.captures.filter { !removedCaptures.contains($0.name) && !$0.name.hasPrefix("_") }
    if remaining.isEmpty {
        // 綴りの検査だけのパターンは黙って落とす
        return (nil, pattern.captures.allSatisfy({ removedCaptures.contains($0.name) }) ? nil : "塗るキャプチャがない")
    }

    // 外す部分は、直前の空白ごと外す
    var characters = Array(text[pattern.range])
    for replacement in replacements.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
        var lower = replacement.range.lowerBound - pattern.range.lowerBound
        let upper = replacement.range.upperBound - pattern.range.lowerBound
        if replacement.text.isEmpty {
            while lower > 0, characters[lower - 1].isWhitespace { lower -= 1 }
        }
        characters.replaceSubrange(lower..<upper, with: Array(replacement.text))
    }
    let leading = String(text[pattern.leading])
    return (Converted(text: leading + String(characters), priority: demoted ? priority - 0.5 : priority), nil)
}

/// `lang` のクエリと、継承するクエリ（前に置く）の一覧
func queryFiles(root: URL, language: String, file: String, visiting: Set<String> = []) throws -> [String] {
    guard !visiting.contains(language) else { throw ConversionError(description: "inherits cycle at \(language)") }
    let url = root.appending(path: "\(language)/\(file)")
    let text = try String(contentsOf: url, encoding: .utf8)
    var result: [String] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        guard line.hasPrefix(";") else { break }
        let body = line.drop(while: { $0 == ";" }).trimmingCharacters(in: .whitespaces)
        guard body.hasPrefix("inherits") else { continue }
        let list = body.dropFirst("inherits".count).drop(while: { $0 == ":" || $0 == " " })
        for parent in list.split(separator: ",") {
            let name = parent.trimmingCharacters(in: CharacterSet(charactersIn: " ()"))
            for inherited in try queryFiles(root: root, language: name, file: file, visiting: visiting.union([language]))
            where !result.contains(inherited) {
                result.append(inherited)
            }
        }
    }
    result.append("\(language)/\(file)")
    return result
}

func run() throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 5 else {
        throw ConversionError(description: "usage: convert-nvim-query.swift <queries-root> <lang> <file> <label>")
    }
    let root = URL(filePath: arguments[1])
    let files = try queryFiles(root: root, language: arguments[2], file: arguments[3])

    var lowered: [Converted] = []
    var raised: [Converted] = []
    var body = ""
    var dropped: [String] = []
    for file in files {
        let text = Array(try String(contentsOf: root.appending(path: file), encoding: .utf8))
        body += "\n; ---- \(file)\n"
        for pattern in try parsePatterns(text, file: file) {
            let (converted, reason) = try convert(pattern, in: text)
            guard let converted else {
                if let reason { dropped.append("\(pattern.file):\(pattern.line) \(reason)") }
                continue
            }
            if converted.priority < 100 {
                lowered.append(converted)
            } else if converted.priority > 100 {
                raised.append(converted)
            } else {
                body += converted.text
            }
        }
        body += "\n"
    }

    var output = """
        ; scripts/update-grammars.sh が作る。直接編集しない。
        ; 元のクエリ: \(arguments[4]) の \(files.map { "runtime/queries/\($0)" }.joined(separator: "、"))
        ; （Apache-2.0）。scripts/convert-nvim-query.swift で、評価しない述語と指示を直し、優先度の順に並べ直した。

        """
    if !dropped.isEmpty {
        output += "; 落としたパターン:\n"
        output += dropped.map { ";   \($0)\n" }.joined()
    }
    if !lowered.isEmpty {
        output += "\n; ---- 優先度の低いパターン（同じ範囲ではほかのパターンに負ける）\n"
        output += lowered.enumerated().sorted { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }
            .map(\.element.text).joined() + "\n"
    }
    output += body
    if !raised.isEmpty {
        output += "\n; ---- 優先度の高いパターン（同じ範囲ではほかのパターンに勝つ）\n"
        output += raised.enumerated().sorted { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }
            .map(\.element.text).joined() + "\n"
    }
    // 継承の指定（ここで連ねたので不要）を除き、行末の空白を除き、空行の連続を 1 つにまとめる
    var lines: [Substring] = []
    for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix(";"),
           line.drop(while: { $0 == ";" }).trimmingCharacters(in: .whitespaces).hasPrefix("inherits") {
            continue
        }
        let trimmed = line.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed()
        let current = Substring(String(trimmed))
        if current.isEmpty, lines.last?.isEmpty ?? true { continue }
        lines.append(current)
    }
    while lines.last?.isEmpty == true { lines.removeLast() }
    print(lines.joined(separator: "\n"))
    for line in dropped {
        FileHandle.standardError.write(Data("    dropped \(line)\n".utf8))
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
