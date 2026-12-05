import AgentKit
import Foundation

/// 入力欄の `@` のメンション（AG-05、計画 3 の T66）。
///
/// 入力欄では、参照を `@` に続くパスの文字列で表す。空白を含むパスは引用符で囲み（`@"My Docs/a.md"`）、フォルダは
/// 末尾に `/` を付け、行の範囲は `#L3`、`#L3-10` を続ける。Claude Code の入力欄と同じ形で、送るときに
/// `contents(of:resolve:)` で `PromptContent.reference` に直す。ワークスペースにないパスは文字のまま送る。
public enum PromptMentions {
    /// 参照のメンションの文字列（`@` を含む）
    public static func mention(for reference: FileReference) -> String {
        var text = "@" + completionText(path: reference.path, isDirectory: reference.isDirectory)
        if let lines = reference.lines {
            text += lines.count == 1 ? "#L\(lines.lowerBound)" : "#L\(lines.lowerBound)-\(lines.upperBound)"
        }
        return text
    }

    /// 補完で `@` の後に入れる文字列。フォルダは末尾に `/`。引用符のないメンションで読めないパス（空白、`@`、`#` を
    /// 含むもの、末尾が句読点のもの）は引用符で囲む
    public static func completionText(path: String, isDirectory: Bool) -> String {
        var path = path
        if isDirectory, !path.hasSuffix("/") {
            path += "/"
        }
        let needsQuotes = path.contains { $0.isWhitespace || $0 == "@" || $0 == "#" }
            || path.unicodeScalars.last.map(trailingPunctuation.contains) == true
        return needsQuotes ? "\"\(path)\"" : path
    }

    // MARK: - 解析

    /// 見つけたメンション。範囲は UTF-16
    public struct Match: Sendable, Hashable {
        public var range: NSRange
        /// `@` と引用符を除いたパス（フォルダの末尾の `/` も除く）
        public var path: String
        /// 末尾に `/` があったか
        public var marksDirectory: Bool
        public var lines: ClosedRange<Int>?
    }

    /// 本文の中のメンションを探す（あるかどうかは確かめない）。`@` の前が語の文字なら（メールアドレスなど）除く
    public static func matches(in text: String) -> [Match] {
        let string = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: string.length)).compactMap { result in
            let quoted = result.range(at: 1)
            var range = result.range
            var raw = string.substring(with: quoted.location != NSNotFound ? quoted : result.range(at: 2))
            var lines: ClosedRange<Int>?
            if let start = integer(string, result.range(at: 3)) {
                let end = integer(string, result.range(at: 4)) ?? start
                lines = start >= 1 && end >= start ? start...end : nil
            } else if quoted.location == NSNotFound {
                // 引用符のないパスの末尾の句読点（`@a.swift,`）は含めない
                let trimmed = raw.trimmingTrailing(in: trailingPunctuation)
                range.length -= (raw as NSString).length - (trimmed as NSString).length
                raw = trimmed
            }
            let marksDirectory = raw.hasSuffix("/")
            while raw.hasSuffix("/") { raw.removeLast() }
            guard !raw.isEmpty else { return nil }
            return Match(range: range, path: raw, marksDirectory: marksDirectory, lines: lines)
        }
    }

    /// 本文を送る内容にする。メンションのうち、`resolve` がファイルかフォルダと答えたもの（nil はない）を参照にし、
    /// 残りは文字のまま送る。前後の文字は、メンションとの間の空白を含めてそのまま文字にする
    ///
    /// - Parameter resolve: パス（ルートからの相対パス）がフォルダなら真、ファイルなら偽、なければ nil
    public static func contents(of text: String, resolve: (String) -> Bool?) -> [PromptContent] {
        let string = text as NSString
        var contents: [PromptContent] = []
        var cursor = 0
        func appendText(upTo end: Int) {
            guard end > cursor else { return }
            let piece = string.substring(with: NSRange(location: cursor, length: end - cursor))
            if case .text(let previous)? = contents.last {
                contents[contents.count - 1] = .text(previous + piece)
            } else {
                contents.append(.text(piece))
            }
        }
        for match in matches(in: text) {
            guard let isDirectory = resolve(match.path), !(match.marksDirectory && !isDirectory) else { continue }
            appendText(upTo: match.range.location)
            contents.append(.reference(FileReference(path: match.path, lines: isDirectory ? nil : match.lines, isDirectory: isDirectory)))
            cursor = NSMaxRange(match.range)
        }
        appendText(upTo: string.length)
        // 前後の空白だけの文字は送らない
        return contents.compactMap { content in
            if case .text(let text) = content, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            return content
        }
    }

    // MARK: - 補完

    /// `location`（挿入位置。UTF-16）の直前の、書きかけのメンションの `@` の後の範囲。`@` だけなら長さ 0。
    /// 書きかけでなければ（空白の後、引用符の中、行の範囲の後）nil
    public static func partialMention(in text: String, at location: Int) -> NSRange? {
        let string = text as NSString
        guard location <= string.length else { return nil }
        var start = location
        while start > 0 {
            let character = string.character(at: start - 1)
            if character == UInt16(UInt8(ascii: "@")) {
                // `@` の前が語の文字なら（メールアドレス）メンションでない
                if start - 1 > 0, let scalar = Unicode.Scalar(string.character(at: start - 2)),
                   CharacterSet.alphanumerics.contains(scalar) {
                    return nil
                }
                let range = NSRange(location: start, length: location - start)
                let partial = string.substring(with: range)
                guard !partial.contains("\""), !partial.contains("#") else { return nil }
                return range
            }
            if let scalar = Unicode.Scalar(character), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
            start -= 1
        }
        return nil
    }

    // MARK: - 字句

    private static let pattern = try! NSRegularExpression(
        pattern: ##"(?<![\w@])@(?:"([^"\n]+)"|([^\s"#@]+))(?:#L(\d+)(?:-L?(\d+))?)?"##
    )
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,;:!?)]}>、。，．！？）」』")

    private static func integer(_ string: NSString, _ range: NSRange) -> Int? {
        range.location == NSNotFound ? nil : Int(string.substring(with: range))
    }
}

private extension String {
    func trimmingTrailing(in set: CharacterSet) -> String {
        var result = self
        while let last = result.unicodeScalars.last, set.contains(last) {
            result.unicodeScalars.removeLast()
        }
        return result
    }
}
