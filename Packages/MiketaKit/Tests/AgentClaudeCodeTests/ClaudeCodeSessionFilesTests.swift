@testable import AgentClaudeCode
import AgentKit
import Foundation
import ProcessKit
import Testing

/// 外部で作られたセッションの一覧（T69。設計書 6.7。AG-10、M11）
struct ClaudeCodeSessionFilesTests {
    /// 一時ディレクトリに `projects` を作る
    final class Fixture {
        let root: URL
        let projects: URL
        let cwd: URL

        init(cwdName: String = "repo") throws {
            root = FileManager.default.temporaryDirectory.appending(path: "session-files-\(UUID().uuidString)", directoryHint: .isDirectory)
            projects = root.appending(path: "projects", directoryHint: .isDirectory)
            cwd = root.appending(path: "work/\(cwdName)", directoryHint: .isDirectory).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        }

        var projectDirectory: URL {
            projects.appending(path: ClaudeCodeSessionFiles.directoryName(for: cwd.path(percentEncoded: false).trimmingSuffix("/")), directoryHint: .isDirectory)
        }

        @discardableResult
        func write(_ name: String, lines: [String], modified: Date, in directory: URL? = nil) throws -> URL {
            let directory = directory ?? projectDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: name)
            try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path(percentEncoded: false))
            return url
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    static func user(_ content: String, extra: String = "") -> String {
        let encoded = String(decoding: try! JSONEncoder().encode(content), as: UTF8.self)
        return #"{"type":"user",\#(extra)"message":{"role":"user","content":\#(encoded)},"sessionId":"x"}"#
    }

    @Test func directoryNameReplacesEveryNonAlphanumericUnit() {
        #expect(ClaudeCodeSessionFiles.directoryName(for: "/Users/a/dev/my_app.v2") == "-Users-a-dev-my-app-v2")
        // UTF-16 の単位ごとに置き換える（CLI の正規表現と同じ）。サロゲートペアは 2 つ
        #expect(ClaudeCodeSessionFiles.directoryName(for: "/作業/😀") == "------")
    }

    @Test func projectsDirectoryFollowsTheConfigDirectory() {
        let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
        #expect(ClaudeCodeSessionFiles.projectsDirectory(environment: ProcessEnvironment(), home: home).path(percentEncoded: false)
            == "/Users/someone/.claude/projects/")
        #expect(ClaudeCodeSessionFiles.projectsDirectory(environment: ProcessEnvironment(["CLAUDE_CONFIG_DIR": "/opt/claude"]), home: home)
            .path(percentEncoded: false) == "/opt/claude/projects/")
    }

    @Test func listsSessionsNewestFirstWithTheirFirstPrompt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let older = UUID().uuidString.lowercased()
        let newer = UUID().uuidString.lowercased()
        try fixture.write("\(older).jsonl", lines: [
            #"{"type":"queue-operation","sessionId":"x"}"#,
            Self.user("<command-name>/init</command-name>"),
            Self.user("Caveat: generated", extra: #""isMeta":true,"#),
            Self.user("sidechain", extra: #""isSidechain":true,"#),
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"x"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"image"},{"type":"text","text":"  画像を見て\n直して "}]}}"#,
            Self.user("second"),
        ], modified: Date(timeIntervalSince1970: 1_000))
        try fixture.write("\(newer).jsonl", lines: [Self.user("最初の発言")], modified: Date(timeIntervalSince1970: 2_000))

        let summaries = await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.projects, cwd: fixture.cwd)
        #expect(summaries == [
            AgentSessionSummary(id: AgentSessionID(newer), provider: .claudeCode, title: "最初の発言", updatedAt: Date(timeIntervalSince1970: 2_000)),
            AgentSessionSummary(id: AgentSessionID(older), provider: .claudeCode, title: "画像を見て\n直して", updatedAt: Date(timeIntervalSince1970: 1_000)),
        ])
    }

    @Test func unreadableAndPromptlessFilesAreExcluded() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let date = Date(timeIntervalSince1970: 1_000)
        let kept = UUID().uuidString.lowercased()
        try fixture.write("\(kept).jsonl", lines: [Self.user("残る")], modified: date)
        // 発言がない、壊れた行だけ、UUID でない名前、拡張子が違う
        try fixture.write("\(UUID().uuidString.lowercased()).jsonl", lines: [#"{"type":"summary","summary":"s"}"#], modified: date)
        try fixture.write("\(UUID().uuidString.lowercased()).jsonl", lines: ["{not json", "\u{0}"], modified: date)
        try fixture.write("agent-1234.jsonl", lines: [Self.user("サブエージェント")], modified: date)
        try fixture.write("\(UUID().uuidString.lowercased()).json", lines: [Self.user("違う拡張子")], modified: date)
        // 読めないファイル
        let unreadable = try fixture.write("\(UUID().uuidString.lowercased()).jsonl", lines: [Self.user("読めない")], modified: date)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path(percentEncoded: false)) }
        // サブディレクトリ（CLI のサブエージェントなど）は読まない
        try fixture.write(
            "\(UUID().uuidString.lowercased()).jsonl", lines: [Self.user("下の階層")], modified: date,
            in: fixture.projectDirectory.appending(path: kept, directoryHint: .isDirectory)
        )

        let summaries = await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.projects, cwd: fixture.cwd)
        #expect(summaries.map(\.title) == ["残る"])
    }

    @Test func otherWorkingDirectoriesAndMissingDirectoriesGiveNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // ほかのフォルダのセッション
        try fixture.write(
            "\(UUID().uuidString.lowercased()).jsonl", lines: [Self.user("ほか")], modified: .now,
            in: fixture.projects.appending(path: "-elsewhere", directoryHint: .isDirectory)
        )
        #expect(await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.projects, cwd: fixture.cwd).isEmpty)
        #expect(await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.root.appending(path: "missing"), cwd: fixture.cwd).isEmpty)
    }

    @Test func onlyTheHeadOfAFileIsRead() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let filler = #"{"type":"assistant","text":""# + String(repeating: "a", count: 200) + #""}"#
        try fixture.write("\(UUID().uuidString.lowercased()).jsonl", lines: [filler, Self.user("後ろ")], modified: .now)
        // 発言の行の途中までしか読めなければ、その行は使わない
        #expect(await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.projects, cwd: fixture.cwd, readLimit: 240).isEmpty)
        #expect(await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.projects, cwd: fixture.cwd, readLimit: 4096).map(\.title) == ["後ろ"])
    }

    @Test func longDirectoryNamesAreMatchedByTheirPrefix() async throws {
        let fixture = try Fixture(cwdName: String(repeating: "long-folder-name/", count: 14) + "end")
        defer { fixture.remove() }
        let name = ClaudeCodeSessionFiles.directoryName(for: fixture.cwd.path(percentEncoded: false).trimmingSuffix("/"))
        #expect(name.count > ClaudeCodeSessionFiles.directoryNameLimit)
        let truncated = fixture.projects.appending(
            path: String(name.prefix(ClaudeCodeSessionFiles.directoryNameLimit)) + "-abc123", directoryHint: .isDirectory
        )
        try fixture.write("\(UUID().uuidString.lowercased()).jsonl", lines: [Self.user("長い")], modified: .now, in: truncated)
        #expect(await ClaudeCodeSessionFiles.summaries(projectsDirectory: fixture.projects, cwd: fixture.cwd).map(\.title) == ["長い"])
    }

    @Test func providerListsNothingWithoutAProjectsDirectory() async throws {
        let provider = ClaudeCodeProvider(configuration: .init(locate: { nil }))
        #expect(try await provider.listSessions(cwd: FileManager.default.temporaryDirectory).isEmpty)

        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("\(UUID().uuidString.lowercased()).jsonl", lines: [Self.user("ある")], modified: .now)
        let projects = fixture.projects
        let configured = ClaudeCodeProvider(configuration: .init(locate: { nil }, projectsDirectory: { projects }))
        #expect(try await configured.listSessions(cwd: fixture.cwd).map(\.title) == ["ある"])
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
