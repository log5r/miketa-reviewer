import Foundation
import Testing
@testable import WorkspaceKit

/// あいまい一致と順位付け（設計 2.5。仕様 NAV-01）。
struct FileNameSearchTests {
    /// `paths` のファイルを入れた索引の写し
    private func snapshot(_ paths: [String]) throws -> FileNameIndexSnapshot {
        let entries = paths.map {
            FileEntry(path: WorkspacePath($0)!, kind: .file, stamp: FileStamp(modificationSeconds: 0, modificationNanoseconds: 0, size: 0))
        }
        var table = FileNameIndexTable()
        table.insert(try PreparedIndexBatch.make(from: entries, scope: .default))
        return table.snapshot
    }

    /// 検索結果の相対パス（順位の順）
    private func search(_ query: String, in paths: [String], limit: Int = FileNameSearch.defaultLimit) throws -> [String] {
        try FileNameSearch.searchSynchronously(query, in: snapshot(paths), limit: limit).map(\.path.description)
    }

    private func match(_ query: String, _ path: String) throws -> FileNameMatch {
        try #require(try FileNameSearch.searchSynchronously(query, in: snapshot([path])).first)
    }

    // MARK: - 一致

    @Test func matchesSubsequencesOnly() throws {
        #expect(try search("fvw", in: ["FileView.swift", "Other.swift"]) == ["FileView.swift"])
        #expect(try search("wvf", in: ["FileView.swift"]).isEmpty)
    }

    @Test func emptyOrBlankQueryMatchesNothing() throws {
        #expect(try search("", in: ["a.txt"]).isEmpty)
        #expect(try search("   ", in: ["a.txt"]).isEmpty)
        // 前後の空白は除く
        #expect(try search("  a.t ", in: ["a.txt"]) == ["a.txt"])
    }

    @Test func ignoresCase() throws {
        #expect(try search("readme", in: ["README.md"]) == ["README.md"])
        #expect(try search("README", in: ["docs/readme.txt"]) == ["docs/readme.txt"])
        // 全角の英字とラテン文字も大文字小文字をそろえる
        #expect(try search("ａｂ", in: ["ＡＢ.txt"]) == ["ＡＢ.txt"])
        #expect(try search("élan", in: ["ÉLAN.md"]) == ["ÉLAN.md"])
    }

    /// 大文字小文字が同じものを、同じ点の中で上にする
    @Test func prefersExactCaseAmongEqualMatches() throws {
        #expect(try search("Readme", in: ["README.txt", "Readme.txt"]) == ["Readme.txt", "README.txt"])
    }

    /// macOS のファイル名は NFC と NFD が混在しうる。どちらで入力しても一致し、強調の位置は NFC の表示に合う
    @Test func normalizesUnicodeBeforeComparing() throws {
        let nfdName = "がっこう_ノート.txt".decomposedStringWithCanonicalMapping
        let nfcQuery = "がっこう".precomposedStringWithCanonicalMapping
        let nfdQuery = "ノート".decomposedStringWithCanonicalMapping

        let byNFC = try match(nfcQuery, "資料/" + nfdName)
        #expect(byNFC.name == "がっこう_ノート.txt".precomposedStringWithCanonicalMapping)
        #expect(byNFC.nameHighlights == [0..<4])
        // 開くパスは保存された形（NFD）のまま
        #expect(byNFC.path.name.unicodeScalars.elementsEqual(nfdName.unicodeScalars))

        let byNFD = try match(nfdQuery, nfdName)
        #expect(byNFD.nameHighlights == [5..<8])
        // 濁点のない文字は、濁点のある文字に一致しない（NFD の分解で一致させない）
        #expect(try search("かっこう", in: [nfdName]).isEmpty)
    }

    // MARK: - 順位

    @Test func prefersConsecutiveMatches() throws {
        #expect(try search("view", in: ["VisualizerExtraWidget.swift", "FileView.swift"]) == [
            "FileView.swift", "VisualizerExtraWidget.swift",
        ])
    }

    @Test func prefersStartsOfWords() throws {
        // 先頭と大文字の境目
        #expect(try search("gs", in: ["gloss.txt", "GitStatus.swift"]) == ["GitStatus.swift", "gloss.txt"])
        // _ の直後
        #expect(try search("ms", in: ["mass.txt", "my_service.txt"]) == ["my_service.txt", "mass.txt"])
        // - と . の直後
        #expect(try search("bt", in: ["about.md", "build-tools.sh"]) == ["build-tools.sh", "about.md"])
        #expect(try search("cj", in: ["cajole.txt", "config.json"]) == ["config.json", "cajole.txt"])
        // / の直後（パスの一致の中で）
        #expect(try search("sm", in: ["xs/xm.txt", "src/main/a.txt"]).first == "src/main/a.txt")
    }

    @Test func prefersNameMatchesOverPathMatches() throws {
        let results = try search("session", in: ["session/notes.txt", "deep/folder/UserSessionStore.swift"])
        #expect(results == ["deep/folder/UserSessionStore.swift", "session/notes.txt"])
    }

    @Test func prefersExactNamesThenShorterOnes() throws {
        #expect(try search("main.swift", in: ["domain.swift", "lib/main.swift", "main.swift.orig"]).first == "lib/main.swift")
        #expect(try search("package", in: ["PackageList.swift", "Package.swift"]) == ["Package.swift", "PackageList.swift"])
        // 同じ名前なら浅いもの
        #expect(try search("index", in: ["a/b/c/index.js", "a/index.js"]) == ["a/index.js", "a/b/c/index.js"])
    }

    @Test func matchesAcrossPathWhenQueryHasSlash() throws {
        let results = try search("kit/sess", in: [
            "Sources/WorkspaceKit/WorkspaceSession.swift",
            "Sources/Other/Session.swift",
        ])
        #expect(results == ["Sources/WorkspaceKit/WorkspaceSession.swift"])
    }

    @Test func respectsTheLimit() throws {
        let paths = (0..<50).map { "dir/file\($0).txt" }
        #expect(try search("file", in: paths, limit: 10).count == 10)
        // 上位は名前の短いもの
        #expect(try search("file", in: paths, limit: 10).prefix(3) == ["dir/file0.txt", "dir/file1.txt", "dir/file2.txt"])
    }

    // MARK: - 強調

    @Test func highlightsMatchedCharactersInName() throws {
        let result = try match("fv", "Sources/FileView.swift")
        #expect(result.name == "FileView.swift")
        #expect(result.directory == "Sources")
        #expect(result.nameHighlights == [0..<1, 4..<5])
        #expect(result.directoryHighlights.isEmpty)
        #expect(try match("view", "FileView.swift").nameHighlights == [4..<8])
    }

    @Test func highlightsPathMatchesInDirectoryAndName() throws {
        let result = try match("src/ma", "src/main.swift")
        #expect(result.directoryHighlights == [0..<3])
        #expect(result.nameHighlights == [0..<2])

        let root = try match("xy", "x/y")
        #expect(root.directory == "x")
        #expect(root.directoryHighlights == [0..<1])
        #expect(root.nameHighlights == [0..<1])
    }

    // MARK: - 並行の検索

    /// 並行に分けて探しても、同期版と同じ結果になる
    @Test func concurrentSearchMatchesSynchronousSearch() async throws {
        var generator = SeededRandomNumberGenerator(seed: 20)
        let words = ["view", "model", "session", "index", "file", "tree", "search", "panel", "quick", "open"]
        var paths: Set<String> = []
        while paths.count < 20_000 {
            let depth = Int.random(in: 1...4, using: &generator)
            let parts = (0..<depth).map { _ in words.randomElement(using: &generator)! + String(Int.random(in: 0..<30, using: &generator)) }
            paths.insert(parts.joined(separator: "/") + ".swift")
        }
        let snapshot = try snapshot(Array(paths))
        for query in ["v", "qo", "sess/idx", "TreeModel"] {
            let concurrent = try await FileNameSearch.search(query, in: snapshot, limit: 50)
            let synchronous = try FileNameSearch.searchSynchronously(query, in: snapshot, limit: 50)
            #expect(concurrent == synchronous, "\(query)")
        }
    }

    @Test func searchStopsWhenCancelled() async throws {
        let snapshot = try snapshot((0..<20_000).map { "d\($0 % 100)/file\($0).txt" })
        let task = Task {
            try await FileNameSearch.search("f", in: snapshot)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

/// 一致の並べ方を求める動的計画法（設計 2.5）
struct FuzzyMatcherTests {
    private func align(_ query: String, _ candidate: String) -> FuzzyMatcher.Alignment? {
        var scratch = FuzzyMatcher.Scratch()
        return FuzzyMatcher.align(FuzzyQuery(query)!, in: Array(candidate.utf16), wantsPositions: true, scratch: &scratch)
    }

    @Test func choosesTheBestAlignmentNotTheLeftmost() throws {
        // 左から貪欲に並べると a と b が離れる。連続する後ろの "ab" に合わせるほうが高い
        let alignment = try #require(align("ab", "xaxxab"))
        #expect(alignment.positions == [4, 5])
        // 語の始まり（大文字の境目）に合わせる
        #expect(align("fb", "fooxbarBaz")?.positions == [0, 7])
    }

    /// 点は、求めた位置の並びを同じ規則で数え直したものと一致する。位置は昇順で、検索語の文字に一致する（種を固定した乱数）
    @Test func scoreMatchesTheReturnedPositions() throws {
        var generator = SeededRandomNumberGenerator(seed: 7)
        let alphabet = Array("abAB_-./1x")
        for _ in 0..<2_000 {
            let candidate = String((0..<Int.random(in: 1...24, using: &generator)).map { _ in alphabet.randomElement(using: &generator)! })
            let query = String((0..<Int.random(in: 1...5, using: &generator)).map { _ in alphabet.randomElement(using: &generator)! })
                .trimmingCharacters(in: .whitespaces)
            guard let prepared = FuzzyQuery(query) else { continue }
            let units = Array(candidate.utf16)
            var scratch = FuzzyMatcher.Scratch()
            let alignment = FuzzyMatcher.align(prepared, in: units, wantsPositions: true, scratch: &scratch)
            #expect((alignment != nil) == FuzzyMatcher.isSubsequence(prepared.folded, of: units), "\(query) in \(candidate)")
            guard let alignment else { continue }
            #expect(alignment.positions == alignment.positions.sorted())
            #expect(Set(alignment.positions).count == prepared.count)
            for (i, position) in alignment.positions.enumerated() {
                #expect(FuzzyText.fold(units[position]) == prepared.folded[i])
            }
            #expect(Int(FuzzyMatcher.score(of: alignment.positions, query: prepared, candidate: units, bonus: scratch.bonus)) == alignment.score)
            // 点だけを求めても同じ
            var other = FuzzyMatcher.Scratch()
            #expect(FuzzyMatcher.align(prepared, in: units, wantsPositions: false, scratch: &other)?.score == alignment.score)
        }
    }

    @Test func fallsBackToGreedyAlignmentForHugeCandidates() throws {
        let candidate = String(repeating: "a", count: FuzzyMatcher.maximumCells) + "b"
        let alignment = try #require(align("ab", candidate))
        #expect(alignment.positions == [0, FuzzyMatcher.maximumCells])
    }
}
