import Foundation
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

/// 名前の検証と名前の付け方（T14。設計 3.5。仕様 FT-02）
struct FileNameRulesTests {
    private let nfc = "caf\u{E9}"
    private let nfd = "cafe\u{301}"

    // MARK: - 検証

    @Test func rejectsMalformedNames() {
        #expect(FileNameRules.problem(with: "") == .empty)
        #expect(FileNameRules.problem(with: "a/b") == .invalidCharacter)
        #expect(FileNameRules.problem(with: "/") == .invalidCharacter)
        #expect(FileNameRules.problem(with: "a\0b") == .invalidCharacter)
        #expect(FileNameRules.problem(with: ".") == .reserved)
        #expect(FileNameRules.problem(with: "..") == .reserved)
        #expect(FileNameRules.problem(with: "...") == nil)
        #expect(FileNameRules.problem(with: ".gitignore") == nil)
        #expect(FileNameRules.problem(with: "a:b") == nil)
        #expect(FileNameRules.problem(with: " ") == nil)
    }

    /// 長さは、ホストが作る形（NFD）の UTF-8 で数える
    @Test func rejectsNamesLongerThan255BytesInNFD() {
        #expect(FileNameRules.problem(with: String(repeating: "a", count: 255)) == nil)
        #expect(FileNameRules.problem(with: String(repeating: "a", count: 256)) == .tooLong)
        // é は NFC で 2 バイト、NFD で 3 バイト
        #expect(FileNameRules.problem(with: String(repeating: "\u{E9}", count: 85)) == nil)
        #expect(FileNameRules.problem(with: String(repeating: "\u{E9}", count: 86)) == .tooLong)
    }

    @Test func detectsCollisionsWithSiblings() {
        let siblings = ["README.md", "src", nfd]
        // 大文字小文字を区別しないボリューム
        #expect(FileNameRules.problem(with: "readme.md", original: nil, siblings: siblings, caseSensitive: false) == .alreadyExists("README.md"))
        #expect(FileNameRules.problem(with: "SRC", original: nil, siblings: siblings, caseSensitive: false) == .alreadyExists("src"))
        // 区別するボリューム
        #expect(FileNameRules.problem(with: "readme.md", original: nil, siblings: siblings, caseSensitive: true) == nil)
        #expect(FileNameRules.problem(with: "README.md", original: nil, siblings: siblings, caseSensitive: true) == .alreadyExists("README.md"))
        // NFC と NFD は同じ名前（どちらのボリュームでも）
        #expect(FileNameRules.problem(with: nfc, original: nil, siblings: siblings, caseSensitive: true) == .alreadyExists(nfd))
        #expect(FileNameRules.problem(with: "new.txt", original: nil, siblings: siblings, caseSensitive: false) == nil)
        // 形の問題を先に返す
        #expect(FileNameRules.problem(with: "", original: nil, siblings: siblings, caseSensitive: false) == .empty)
    }

    /// 自分自身の大文字小文字だけの変更は衝突としない。別の項目との大文字小文字違いは衝突
    @Test func caseOnlyRenameOfItselfIsAllowed() {
        let siblings = ["readme.md", "other.md"]
        #expect(FileNameRules.problem(with: "README.md", original: "readme.md", siblings: siblings, caseSensitive: false) == nil)
        #expect(FileNameRules.problem(with: "OTHER.md", original: "readme.md", siblings: siblings, caseSensitive: false) == .alreadyExists("other.md"))
        #expect(FileNameRules.problem(with: "README.md", original: "readme.md", siblings: siblings, caseSensitive: true) == nil)
    }

    // MARK: - 名前の付け方

    @Test func availableNameNumbersBeforeTheExtension() {
        #expect(FileNameRules.availableName("untitled folder", isDirectory: true, siblings: [], caseSensitive: false) == "untitled folder")
        #expect(FileNameRules.availableName("untitled folder", isDirectory: true, siblings: ["untitled folder"], caseSensitive: false) == "untitled folder 2")
        #expect(FileNameRules.availableName(
            "untitled folder", isDirectory: true, siblings: ["Untitled Folder", "untitled folder 2"], caseSensitive: false
        ) == "untitled folder 3")
        #expect(FileNameRules.availableName("untitled folder", isDirectory: true, siblings: ["Untitled Folder"], caseSensitive: true) == "untitled folder")
        #expect(FileNameRules.availableName("a.txt", isDirectory: false, siblings: ["a.txt"], caseSensitive: false) == "a 2.txt")
    }

    @Test func duplicateNamesFollowFinder() {
        func duplicate(_ name: String, isDirectory: Bool = false, siblings: [String] = [], word: String = "copy") -> String {
            FileNameRules.duplicateName(of: name, isDirectory: isDirectory, copyWord: word, siblings: [name] + siblings, caseSensitive: false)
        }
        #expect(duplicate("a.txt") == "a copy.txt")
        #expect(duplicate("a.txt", siblings: ["a copy.txt"]) == "a copy 2.txt")
        #expect(duplicate("a.txt", siblings: ["A Copy.txt", "a copy 2.txt"]) == "a copy 3.txt")
        // 既に「copy」「copy N」で終わる名前は、その番号から続ける
        #expect(duplicate("a copy.txt") == "a copy 2.txt")
        #expect(duplicate("a copy 2.txt") == "a copy 3.txt")
        #expect(duplicate("a copy 2.txt", siblings: ["a copy 3.txt"]) == "a copy 4.txt")
        // 拡張子のない名前、ドットファイル、フォルダ
        #expect(duplicate("Makefile") == "Makefile copy")
        #expect(duplicate(".gitignore") == ".gitignore copy")
        #expect(duplicate("src", isDirectory: true) == "src copy")
        #expect(duplicate("v1.2", isDirectory: true) == "v1.2 copy")
        #expect(duplicate("archive.tar.gz") == "archive.tar copy.gz")
        // 語はアプリが渡す（日本語の Finder と同じ形）
        #expect(duplicate("a.txt", word: "のコピー") == "a のコピー.txt")
        #expect(duplicate("a.txt", siblings: ["a のコピー.txt"], word: "のコピー") == "a のコピー 2.txt")
        // 「copy」だけの名前は語でなく元の名前として扱う
        #expect(duplicate("copy.txt") == "copy copy.txt")
    }

    /// 長さの上限を超えるときは、拡張子の前を縮める
    @Test func longNamesAreShortenedBeforeTheExtension() {
        let name = String(repeating: "a", count: 251) + ".txt"
        let duplicated = FileNameRules.duplicateName(of: name, isDirectory: false, copyWord: "copy", siblings: [name], caseSensitive: false)
        #expect(duplicated.hasSuffix(" copy.txt"))
        #expect(duplicated.utf8.count == FileNameRules.maximumByteCount)
        let numbered = FileNameRules.availableName(name, isDirectory: false, siblings: [name], caseSensitive: false)
        #expect(numbered.hasSuffix(" 2.txt"))
        #expect(numbered.utf8.count <= FileNameRules.maximumByteCount)
    }

    /// 名前の編集で選ぶ範囲は拡張子の前（UTF-16）。フォルダは全体
    @Test func baseNameRangeExcludesTheExtension() {
        #expect(FileNameRules.baseNameRange(of: "main.swift", isDirectory: false) == 0..<4)
        #expect(FileNameRules.baseNameRange(of: "README", isDirectory: false) == 0..<6)
        #expect(FileNameRules.baseNameRange(of: ".gitignore", isDirectory: false) == 0..<10)
        #expect(FileNameRules.baseNameRange(of: "a.", isDirectory: false) == 0..<2)
        #expect(FileNameRules.baseNameRange(of: "Sources.d", isDirectory: true) == 0..<9)
        #expect(FileNameRules.baseNameRange(of: "😀.txt", isDirectory: false) == 0..<2)
    }

    // MARK: - 複数選択の対象

    @Test func outermostKeepsOnlyParents() {
        let paths = [path("a/b.txt"), path("c.txt"), path("a"), path("d/e/f"), path("d/e"), path("c.txt"), path("ab")]
        #expect(WorkspacePath.outermost(paths) == [path("c.txt"), path("a"), path("d/e"), path("ab")])
        #expect(WorkspacePath.outermost([path("x/y"), path("x/z")]) == [path("x/y"), path("x/z")])
        #expect(WorkspacePath.outermost([]) == [])
    }
}
