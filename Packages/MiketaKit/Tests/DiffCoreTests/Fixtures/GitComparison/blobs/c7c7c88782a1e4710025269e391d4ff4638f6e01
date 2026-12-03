import AppKit
import Foundation
@testable import MiketaReviewer
import Testing

/// 第三者のライセンス表記（NFR-18、設計書 1.1）。
@MainActor
struct ThirdPartyNoticesTests {
    /// リポジトリの根（このファイルの 2 つ上）
    private static let repositoryRoot = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()

    nonisolated private static let resolvedFiles = [
        "Packages/MiketaKit/Package.resolved",
        "MiketaReviewer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
    ]

    /// Package.resolved の依存（identity と版）
    private static func pinnedDependencies(in relativePath: String) throws -> [ThirdPartyNotices.Entry] {
        struct Resolved: Decodable {
            struct Pin: Decodable {
                struct State: Decodable { var version: String?; var revision: String }
                var identity: String
                var state: State
            }
            var pins: [Pin]
        }
        let data = try Data(contentsOf: repositoryRoot.appending(path: relativePath))
        return try JSONDecoder().decode(Resolved.self, from: data).pins.map {
            ThirdPartyNotices.Entry(name: $0.identity, version: $0.state.version ?? $0.state.revision)
        }
    }

    /// 文法の固定ファイルの文法とクエリの取り込み元（nvim-treesitter）。リポジトリ名と ref
    private static func pinnedGrammars() throws -> [ThirdPartyNotices.Entry] {
        let lock = try String(contentsOf: repositoryRoot.appending(path: "scripts/grammars.lock"), encoding: .utf8)
        return lock.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            let columns = trimmed.split(whereSeparator: \.isWhitespace)
            // id target repository ref revision license path queries
            guard columns.count == 8 else { return nil }
            let repository = URL(string: String(columns[2]))!.deletingPathExtension().lastPathComponent
            return ThirdPartyNotices.Entry(name: repository, version: String(columns[3]))
        }
    }

    @Test func noticesAreBundledWithTheApp() throws {
        let notices = try ThirdPartyNotices.load()
        #expect(!notices.text.isEmpty)
        #expect(!notices.entries.isEmpty)
    }

    /// 2 つの Package.resolved のすべての依存が、同じ版で載っている。
    @Test(arguments: resolvedFiles)
    func listsEveryPinnedDependency(resolvedFile: String) throws {
        let entries = Set(try ThirdPartyNotices.load().entries)
        let pins = try Self.pinnedDependencies(in: resolvedFile)
        #expect(!pins.isEmpty)
        for pin in pins {
            #expect(entries.contains(pin), "missing notice for \(pin.name) \(pin.version) in \(resolvedFile)")
        }
    }

    /// 文法の固定ファイルのすべての文法とクエリの取り込み元が、同じ ref で載っている。
    @Test func listsEveryImportedGrammar() throws {
        let entries = Set(try ThirdPartyNotices.load().entries)
        let grammars = try Self.pinnedGrammars()
        #expect(!grammars.isEmpty)
        #expect(grammars.contains { $0.name == "nvim-treesitter" })
        for grammar in grammars {
            #expect(entries.contains(grammar), "missing notice for \(grammar.name) \(grammar.version)")
        }
    }

    /// 固定ファイルの行（id、target）。target はクエリの取り込み元の行では `-`
    private static func lockRows() throws -> [(id: String, target: String)] {
        let lock = try String(contentsOf: repositoryRoot.appending(path: "scripts/grammars.lock"), encoding: .utf8)
        return lock.split(separator: "\n").compactMap { line in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count == 8, !columns[0].hasPrefix("#") else { return nil }
            return (String(columns[0]), String(columns[1]))
        }
    }

    private static func directoryNames(in relativePath: String) throws -> Set<String> {
        let url = repositoryRoot.appending(path: relativePath, directoryHint: .isDirectory)
        let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])
        return Set(try contents.filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            .map(\.lastPathComponent))
    }

    /// 取り込んだ文法の C ターゲット、同梱するクエリ、クエリの取り込み元が、どれも固定ファイルにある
    /// （固定ファイルを通さずに取り込んだものがあると、上の検査では表記の漏れに気づけない）。
    @Test func everyImportedGrammarAndQueryIsInTheLock() throws {
        let rows = try Self.lockRows()
        let grammarRows = rows.filter { $0.target != "-" }
        #expect(try Self.directoryNames(in: "Packages/MiketaGrammars/Sources")
            == Set(grammarRows.map(\.target) + ["MiketaGrammars"]))
        #expect(try Self.directoryNames(in: "Packages/MiketaGrammars/Sources/MiketaGrammars/Queries")
            == Set(grammarRows.map(\.id)))
        #expect(try Self.directoryNames(in: "Packages/MiketaGrammars/QuerySources")
            == Set(rows.filter { $0.target == "-" }.map(\.id)))
    }

    /// 同じ項目を 2 度載せない（同じリポジトリから取り込んだ typescript と tsx など）。
    @Test func listsEachEntryOnce() throws {
        let entries = try ThirdPartyNotices.load().entries
        #expect(entries.count == Set(entries).count)
    }

    /// 載っているのは依存と文法だけ（古い項目が残っていない）。
    @Test func listsNothingElse() throws {
        let expected = try Self.pinnedDependencies(in: Self.resolvedFiles[0]) + Self.pinnedGrammars()
        #expect(Set(try ThirdPartyNotices.load().entries) == Set(expected))
    }

    @Test func parsesEntryHeadings() {
        let separator = String(repeating: "=", count: 80)
        let text = "\(separator)\nfoo 1.2.3\nhttps://example.com/foo\n\(separator)\n\nLicense text\n"
            + "\(separator)\nbar v0.1\nhttps://example.com/bar\n\(separator)\n\nMore text\n"
        #expect(ThirdPartyNotices(text: text).entries == [.init(name: "foo", version: "1.2.3"),
                                                         .init(name: "bar", version: "v0.1")])
    }

    @Test func helpMenuShowsAcknowledgments() throws {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let item = try #require(mainMenu.helpMenu.items.first {
            $0.action == #selector(AppDelegate.showAcknowledgments(_:))
        })
        #expect(item.title == String(localized: "Acknowledgments"))
        #expect(item.target == nil)
        #expect(item.isEnabled)
    }

    @Test func windowShowsReadOnlyNotices() throws {
        let notices = try ThirdPartyNotices.load()
        let controller = AcknowledgmentsWindowController(notices: notices)
        let window = try #require(controller.window)
        #expect(window.title == String(localized: "Acknowledgments"))
        #expect(window.accessibilityIdentifier() == AcknowledgmentsWindowController.windowIdentifier)
        #expect(window.tabbingMode == .disallowed)
        #expect(controller.textView.string == notices.text)
        #expect(!controller.textView.isEditable)
        #expect(controller.textView.isSelectable)
        #expect(controller.textView.accessibilityIdentifier() == AcknowledgmentsWindowController.textViewIdentifier)
        #expect(controller.textView.accessibilityLabel() == String(localized: "Acknowledgments"))
    }
}
