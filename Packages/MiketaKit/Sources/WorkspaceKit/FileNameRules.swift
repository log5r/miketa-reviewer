import Foundation

/// 名前の検証で見つかった問題（設計 3.5。仕様 FT-02）
public enum FileNameProblem: Sendable, Hashable {
    /// 空
    case empty
    /// `/` か NUL を含む
    case invalidCharacter
    /// `.` か `..`
    case reserved
    /// NFD の UTF-8 で `FileNameRules.maximumByteCount` バイトを超える（ホストは NFD で作る）
    case tooLong
    /// 兄弟と衝突する。値はその兄弟の名前
    case alreadyExists(String)
}

/// 名前の検証と名前の付け方（設計 3.5。T14）。どれも純粋な関数で、ディスクに触れない。
///
/// 兄弟の名前と、ボリュームが大文字小文字を区別するか（`FileManaging.namesAreCaseSensitive(in:)`）は呼び出し側が渡す。
/// 名前の比較は正準等価（NFC と NFD の同じ名前は同じ）で、大文字小文字を区別しないボリュームでは大文字小文字も無視する。
public enum FileNameRules {
    /// 名前の長さの上限（NFD の UTF-8 のバイト数）
    public static let maximumByteCount = 255

    /// 名前そのものの問題（兄弟を見ない）。なければ nil
    public static func problem(with name: String) -> FileNameProblem? {
        if name.isEmpty { return .empty }
        if name.contains("/") || name.contains("\0") { return .invalidCharacter }
        if name == "." || name == ".." { return .reserved }
        if byteCount(of: name) > maximumByteCount { return .tooLong }
        return nil
    }

    /// 名前の検証。なければ nil。
    ///
    /// - Parameters:
    ///   - original: 名前変更の元の名前（新規は nil）。兄弟の中の元の名前自身とは衝突としない（大文字小文字だけの変更を許す）
    ///   - siblings: 同じディレクトリにある名前（ホストの一覧。表示しない `.DS_Store` なども含める）
    public static func problem(
        with name: String,
        original: String?,
        siblings: some Sequence<String>,
        caseSensitive: Bool
    ) -> FileNameProblem? {
        if let problem = problem(with: name) { return problem }
        for sibling in siblings {
            if let original, sibling == original { continue }
            if namesCollide(name, sibling, caseSensitive: caseSensitive) {
                return .alreadyExists(sibling)
            }
        }
        return nil
    }

    /// 2 つの名前が同じディレクトリで衝突するか。正準等価で比べ、`caseSensitive` が偽なら大文字小文字も無視する
    public static func namesCollide(_ lhs: String, _ rhs: String, caseSensitive: Bool) -> Bool {
        if caseSensitive { return lhs == rhs }
        return lhs.compare(rhs, options: [.caseInsensitive]) == .orderedSame
    }

    /// 兄弟と重ならない名前（新規作成）。`name` が空いていればそのまま、なければ「name 2」「name 3」…（拡張子の前に番号）
    public static func availableName(
        _ name: String,
        isDirectory: Bool,
        siblings: some Sequence<String>,
        caseSensitive: Bool
    ) -> String {
        let siblings = Array(siblings)
        let (base, pathExtension) = split(name, isDirectory: isDirectory)
        let plain = fitting(base: base, suffix: "", pathExtension: pathExtension)
        if !isTaken(plain, in: siblings, caseSensitive: caseSensitive) { return plain }
        return firstAvailable(base: base, pathExtension: pathExtension, siblings: siblings, caseSensitive: caseSensitive) { " \($0)" }
    }

    /// 複製の名前（Finder と同じ）。「a.txt」→「a copy.txt」→「a copy 2.txt」…。
    /// 元の名前が既に「… copy」「… copy N」で終わっていれば、その番号から続ける（「a copy.txt」の複製は「a copy 2.txt」）。
    ///
    /// - Parameter copyWord: 名前に足す語（"copy"、"のコピー"）。ユーザーに見える文字列なので、アプリが渡す（設計 9 章）
    public static func duplicateName(
        of name: String,
        isDirectory: Bool,
        copyWord: String,
        siblings: some Sequence<String>,
        caseSensitive: Bool
    ) -> String {
        let siblings = Array(siblings)
        let (base, pathExtension) = split(name, isDirectory: isDirectory)
        let marker = " " + copyWord
        var root = base
        var first = 1
        if base.count > marker.count, base.hasSuffix(marker) {
            root = String(base.dropLast(marker.count))
            first = 2
        } else if let range = base.range(of: marker + " ", options: .backwards), range.lowerBound != base.startIndex {
            let digits = base[range.upperBound...]
            if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(digits), number >= 2 {
                root = String(base[..<range.lowerBound])
                first = number + 1
            }
        }
        var number = first
        while true {
            let suffix = number == 1 ? marker : "\(marker) \(number)"
            let candidate = fitting(base: root, suffix: suffix, pathExtension: pathExtension)
            if !isTaken(candidate, in: siblings, caseSensitive: caseSensitive) { return candidate }
            number += 1
        }
    }

    /// 拡張子を除いた部分の範囲（UTF-16）。名前の編集で選ぶ範囲（Finder の慣習）。フォルダは全体
    public static func baseNameRange(of name: String, isDirectory: Bool) -> Range<Int> {
        0..<split(name, isDirectory: isDirectory).base.utf16.count
    }

    // MARK: - 内部

    /// 名前を拡張子の前と拡張子（`.` を含む）に分ける。拡張子は、ファイルの名前の最後の `.` から後ろ（`.` の前と後ろが
    /// 空でないとき）。フォルダは拡張子を持たない
    static func split(_ name: String, isDirectory: Bool) -> (base: String, pathExtension: String) {
        guard !isDirectory, let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else {
            return (name, "")
        }
        return (String(name[..<dot]), String(name[dot...]))
    }

    /// ホストが作る形（NFD）の UTF-8 のバイト数
    static func byteCount(of name: String) -> Int {
        name.decomposedStringWithCanonicalMapping.utf8.count
    }

    private static func isTaken(_ name: String, in siblings: [String], caseSensitive: Bool) -> Bool {
        siblings.contains { namesCollide(name, $0, caseSensitive: caseSensitive) }
    }

    private static func firstAvailable(
        base: String,
        pathExtension: String,
        siblings: [String],
        caseSensitive: Bool,
        suffix: (Int) -> String
    ) -> String {
        var number = 2
        while true {
            let candidate = fitting(base: base, suffix: suffix(number), pathExtension: pathExtension)
            if !isTaken(candidate, in: siblings, caseSensitive: caseSensitive) { return candidate }
            number += 1
        }
    }

    /// 長さの上限に収まるよう、拡張子の前を後ろから縮めてつなぐ
    private static func fitting(base: String, suffix: String, pathExtension: String) -> String {
        var base = base
        while byteCount(of: base + suffix + pathExtension) > maximumByteCount, !base.isEmpty {
            base.removeLast()
        }
        return base + suffix + pathExtension
    }
}

extension WorkspacePath {
    /// ファイル操作の対象。親と子が両方あれば親だけを残す（重複も除き、順序は保つ。設計 2.5）
    public static func outermost(_ paths: some Sequence<WorkspacePath>) -> [WorkspacePath] {
        let all = Array(paths)
        let set = Set(all)
        var seen = Set<WorkspacePath>()
        return all.filter { path in
            !path.selfAndAncestors.dropLast().contains(where: set.contains) && seen.insert(path).inserted
        }
    }
}
