import Foundation

/// アプリに同梱した第三者のライセンス表記（設計書 1.1、NFR-18）。
///
/// ファイル（`ThirdPartyNotices.txt`）は `scripts/update-third-party-notices.sh` が作る。各項目は、区切りの行の
/// 次の行に「名前 版」を書いた形をしている。
struct ThirdPartyNotices: Equatable {
    /// 表記の 1 項目の見出し
    struct Entry: Hashable {
        var name: String
        var version: String
    }

    enum LoadError: Error {
        /// アプリに表記のファイルがない（ビルドの誤り）
        case resourceMissing
    }

    static let resourceName = "ThirdPartyNotices"
    static let resourceExtension = "txt"
    private static let separator = String(repeating: "=", count: 80)

    /// 表記の全文
    let text: String

    /// `bundle` に同梱した表記を読む。
    static func load(from bundle: Bundle = .main) throws -> ThirdPartyNotices {
        guard let url = bundle.url(forResource: resourceName, withExtension: resourceExtension) else {
            throw LoadError.resourceMissing
        }
        return ThirdPartyNotices(text: try String(contentsOf: url, encoding: .utf8))
    }

    /// 各項目の見出し（載っている順）
    var entries: [Entry] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var entries: [Entry] = []
        var index = 0
        // 区切り、見出し、出どころ、区切りの 4 行で 1 つの見出しになる
        while index + 3 < lines.count {
            if lines[index] == Self.separator, lines[index + 3] == Self.separator {
                let heading = lines[index + 1].split(separator: " ", maxSplits: 1)
                if heading.count == 2 {
                    entries.append(Entry(name: String(heading[0]), version: String(heading[1])))
                }
                index += 4
            } else {
                index += 1
            }
        }
        return entries
    }
}
