/// 行内差分の粒度（仕様 DF-02）
public enum InlineGranularity: Sendable, Hashable, CaseIterable {
    /// 単語単位（既定）
    case word
    /// 文字（書記素クラスタ）単位
    case character
}

/// 行内差分のトークン（行の中の範囲）
struct InlineToken {
    /// 行の中の UTF-16 の範囲
    var utf16: Range<Int>
    /// 行の中の文字列の範囲
    var text: Range<String.Index>
    /// 文字（書記素クラスタ）の数
    var characterCount: Int
    /// 空白以外の文字の数
    var nonWhitespaceCount: Int
}

/// 行をトークンに分ける（設計書 8.2、仕様 10.4）。
///
/// 単語単位では、英数字と `_` の連続、空白の連続を 1 つにし、漢字・かなと記号は 1 文字ずつにする。
/// ASCII でない英字と数字は、ASCII の英数字と同じく連続を 1 つの単語にする（暫定。設計書 11 章）。
/// 文字は書記素クラスタで数えるので、絵文字や結合文字を割らない。
public enum InlineTokenizer {
    /// トークンの UTF-16 の範囲（分割だけを測る性能テストのために公開する）
    public static func tokenRanges(in line: String, granularity: InlineGranularity) -> [Range<Int>] {
        tokens(in: line, granularity: granularity).map(\.utf16)
    }

    private enum Kind {
        /// 連続を 1 つにする英数字
        case word
        /// 連続を 1 つにする空白
        case space
        /// 1 文字ずつ（漢字・かな、記号）
        case single
    }

    static func tokens(in line: String, granularity: InlineGranularity) -> [InlineToken] {
        var tokens: [InlineToken] = []
        var current: (kind: Kind, token: InlineToken)?
        var index = line.startIndex
        var offset = 0
        for character in line {
            let next = line.index(after: index)
            let length = character.utf16.count
            let kind = granularity == .character ? .single : classify(character)
            let isWhitespace = kind == .space || (granularity == .character && isSpace(character))
            if var open = current, open.kind == kind, kind != .single {
                open.token.utf16 = open.token.utf16.lowerBound..<(offset + length)
                open.token.text = open.token.text.lowerBound..<next
                open.token.characterCount += 1
                open.token.nonWhitespaceCount += isWhitespace ? 0 : 1
                current = open
            } else {
                if let open = current { tokens.append(open.token) }
                current = (kind, InlineToken(
                    utf16: offset..<(offset + length), text: index..<next,
                    characterCount: 1, nonWhitespaceCount: isWhitespace ? 0 : 1))
            }
            index = next
            offset += length
        }
        if let open = current { tokens.append(open.token) }
        return tokens
    }

    private static func isSpace(_ character: Character) -> Bool {
        character.unicodeScalars.first!.properties.isWhitespace
    }

    private static func classify(_ character: Character) -> Kind {
        let scalar = character.unicodeScalars.first!
        if scalar.isASCII {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: return .word
            case 0x20, 0x09: return .space
            default: return scalar.properties.isWhitespace ? .space : .single
            }
        }
        let properties = scalar.properties
        if properties.isWhitespace { return .space }
        if properties.isIdeographic || isKana(scalar.value) { return .single }
        if properties.isAlphabetic || properties.numericType != nil { return .word }
        return .single
    }

    /// ひらがな、カタカナ（長音符を含む）、カタカナの拡張、半角カタカナ
    private static func isKana(_ value: UInt32) -> Bool {
        (0x3040...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value) || (0xFF66...0xFF9F).contains(value)
    }
}
