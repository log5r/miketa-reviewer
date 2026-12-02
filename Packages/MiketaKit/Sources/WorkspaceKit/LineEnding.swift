/// 改行コード（仕様 ED-05、設計書 8.1）。
public enum LineEnding: Sendable, Hashable, CaseIterable {
    /// LF（`\n`）
    case lf
    /// CRLF（`\r\n`）。1 つの区切りとして扱う
    case crlf
    /// CR（`\r`）
    case cr

    /// 改行コードの文字列
    public var string: String {
        switch self {
        case .lf: "\n"
        case .crlf: "\r\n"
        case .cr: "\r"
        }
    }

    /// UTF-16 単位の長さ
    public var utf16Length: Int {
        self == .crlf ? 2 : 1
    }
}

/// 改行コードごとの数と、多数派・混在の判定（設計書 8.1）。
public struct LineEndingStatistics: Sendable, Hashable {
    public var lf: Int
    public var crlf: Int
    public var cr: Int

    public init(lf: Int = 0, crlf: Int = 0, cr: Int = 0) {
        self.lf = lf
        self.crlf = crlf
        self.cr = cr
    }

    /// 改行の総数
    public var total: Int { lf + crlf + cr }

    public func count(of ending: LineEnding) -> Int {
        switch ending {
        case .lf: lf
        case .crlf: crlf
        case .cr: cr
        }
    }

    /// 多数派の改行コード。改行がなければ nil。
    ///
    /// 同数のときは LF、CRLF、CR の順に優先する（`LineEnding.allCases` の順）。
    public var dominant: LineEnding? {
        guard total > 0 else { return nil }
        var best = LineEnding.allCases[0]
        for ending in LineEnding.allCases.dropFirst() where count(of: ending) > count(of: best) {
            best = ending
        }
        return best
    }

    /// 2 種類以上の改行コードが含まれるか
    public var isMixed: Bool {
        LineEnding.allCases.count { count(of: $0) > 0 } >= 2
    }

    mutating func add(_ ending: LineEnding, _ amount: Int = 1) {
        switch ending {
        case .lf: lf += amount
        case .crlf: crlf += amount
        case .cr: cr += amount
        }
    }
}
