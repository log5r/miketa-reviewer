import WorkspaceKit

/// エディタの入力の規則（改行コード、自動インデント、Tab キー）。ビューに依存しない純粋な関数にしてある。
nonisolated enum TextInputRules {
    /// `text` に含まれる改行（CRLF、CR、LF。混在も含む）をすべて `ending` にそろえる（仕様 ED-05、計画 8 章 E2）。
    static func normalizingLineEndings(_ text: String, to ending: LineEnding) -> String {
        guard needsNormalization(text, to: ending) else { return text }
        let replacement = Array(ending.string.utf16)
        var units: [UInt16] = []
        units.reserveCapacity(text.utf16.count)
        var previousWasCR = false
        for unit in text.utf16 {
            if unit == lf, previousWasCR {
                // CRLF の LF。CR のところで改行を入れたので読み飛ばす
                previousWasCR = false
                continue
            }
            previousWasCR = unit == cr
            if unit == cr || unit == lf {
                units.append(contentsOf: replacement)
            } else {
                units.append(unit)
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// `text` の改行に `ending` と違うものがあるか
    static func needsNormalization(_ text: String, to ending: LineEnding) -> Bool {
        var pendingCR = false
        for unit in text.utf16 {
            if pendingCR {
                pendingCR = false
                if unit == lf {
                    if ending != .crlf { return true }
                    continue
                }
                if ending != .cr { return true }
            }
            if unit == cr {
                pendingCR = true
            } else if unit == lf, ending != .lf {
                return true
            }
        }
        return pendingCR && ending != .cr
    }

    /// 行の先頭の空白（スペースとタブ）。`linePrefix` は行頭から挿入位置までの文字列で、
    /// 挿入位置がインデントの途中なら、そこまでを返す
    static func leadingIndentation(of linePrefix: String) -> Substring {
        linePrefix.prefix { $0 == " " || $0 == "\t" }
    }

    /// 行頭から `linePrefix` の終わりまでの表示上の桁数。タブは次のタブ位置まで進める
    static func column(of linePrefix: String, tabWidth: Int) -> Int {
        var column = 0
        for unit in linePrefix.utf16 {
            if unit == tab {
                column += tabWidth - column % tabWidth
            } else if !UTF16.isTrailSurrogate(unit) {
                column += 1
            }
        }
        return column
    }

    /// Tab キーで入れる文字列。タブでインデントする文書はタブ、スペースの文書は次のインデント位置までのスペース
    static func tabInsertion(for indentation: Indentation, column: Int) -> String {
        switch indentation {
        case .tabs:
            return "\t"
        case .spaces(let width):
            let unit = max(width ?? 1, 1)
            return String(repeating: " ", count: unit - column % unit)
        }
    }

    private static let cr: UInt16 = 0x0D
    private static let lf: UInt16 = 0x0A
    private static let tab: UInt16 = 0x09
}
