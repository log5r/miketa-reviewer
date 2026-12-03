/// インデントの種類（仕様 ED-05、設計書 8.1）。
public enum Indentation: Sendable, Hashable {
    /// タブでインデントする
    case tabs
    /// スペースでインデントする。幅が判定できなかったときは nil（設定のタブ幅を使う）
    case spaces(width: Int?)

    /// 文書の各行の先頭の空白を見てインデントの種類を判定する。判定できなければ nil（設定の既定に従う）。
    ///
    /// 規則:
    /// - 空白だけの行、スペース 1 個だけのインデント（ブロックコメントの ` *` などの桁揃え）、
    ///   スペースの後にタブが続く行は数えない。
    /// - タブで始まる行とスペースで始まる行を数え、多いほうにする。同数（どちらも 0 を含む）なら nil。
    /// - スペースの幅は、スペースでインデントした行が直前の行（数えない行を除く。タブで始まる行の直後は
    ///   比べない）より深くなった差のうち 2〜8 のものの最頻値。同数なら小さいほう。差が 1 つもなければ nil。
    public static func detect(in text: String) -> Indentation? {
        // キャンセルを確かめないので投げない
        try! detect(in: text, checkingCancellation: false)
    }

    static func detect(in text: String, checkingCancellation: Bool) throws -> Indentation? {
        var tabLines = 0
        var spaceLines = 0
        var widthCounts = [Int](repeating: 0, count: 9)
        var previousSpaces: Int? = 0
        var lineNumber = 0

        // 行の先頭の空白の状態
        var atLineStart = true
        var leadingSpaces = 0
        var startsWithTab = false
        var mixed = false
        var finishedLeading = false

        func endLine() {
            defer {
                atLineStart = true
                leadingSpaces = 0
                startsWithTab = false
                mixed = false
                finishedLeading = false
            }
            // 空白だけの行と、桁揃えらしい行は数えない
            guard finishedLeading, !mixed else { return }
            if startsWithTab {
                tabLines += 1
                previousSpaces = nil
                return
            }
            guard leadingSpaces != 1 else { return }
            if leadingSpaces > 0 { spaceLines += 1 }
            if let previous = previousSpaces {
                let difference = leadingSpaces - previous
                if (2...8).contains(difference) { widthCounts[difference] += 1 }
            }
            previousSpaces = leadingSpaces
        }

        // CR、LF、CRLF のどれも行の区切りにする
        var previousWasCR = false
        for unit in text.utf16 {
            if unit == LineIndex.lf, previousWasCR {
                previousWasCR = false
                continue
            }
            previousWasCR = unit == LineIndex.cr
            if unit == LineIndex.lf || unit == LineIndex.cr {
                endLine()
                lineNumber += 1
                if checkingCancellation, lineNumber % 4096 == 0 { try Task.checkCancellation() }
                continue
            }
            guard !finishedLeading else { continue }
            switch unit {
            case 0x20:
                if !startsWithTab { leadingSpaces += 1 }
            case 0x09:
                if atLineStart {
                    startsWithTab = true
                } else if !startsWithTab {
                    mixed = true
                }
            default:
                finishedLeading = true
            }
            atLineStart = false
        }
        endLine()

        if tabLines > spaceLines { return .tabs }
        guard spaceLines > tabLines else { return nil }
        var width: Int?
        var widthCount = 0
        for candidate in 2...8 where widthCounts[candidate] > widthCount {
            width = candidate
            widthCount = widthCounts[candidate]
        }
        return .spaces(width: width)
    }
}
