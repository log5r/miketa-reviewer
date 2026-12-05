import AgentClaudeCode
import AgentKit
import Foundation
import LocalHost
import ProcessKit
import Testing

/// 実際の `claude` を使うテスト（設計書 10.1。T59）。利用者のアカウントで動くので、`MIKETA_LIVE_AGENT_TESTS=1` の
/// ときだけ動かす。費用を抑えるため、モデルは haiku にする
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MIKETA_LIVE_AGENT_TESTS"] == "1"),
    .serialized,
    .timeLimit(.minutes(5))
)
struct ClaudeCodeLiveTests {
    /// ログインシェルから環境を取り、PATH から `claude` を探すプロバイダ
    static let provider: ClaudeCodeProvider = {
        let shell = ShellEnvironment(configuration: .current())
        shell.start()
        return ClaudeCodeProvider.local(LocalAgentConfiguration(shellEnvironment: shell))
    }()

    private static func makeDirectory() throws -> URL {
        let directory = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "ClaudeCodeLive-\(UUID().uuidString)", directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// ターンの終わりまで読み、本文と、`result` の session_id と、終わりの理由を返す
    private static func readTurn(
        _ iterator: inout AsyncStream<AgentEvent>.Iterator,
        interruptingWith session: (any AgentSession)? = nil
    ) async throws -> (text: String, sessionID: String?, stopReason: StopReason?) {
        var text = ""
        var interrupted = false
        var sessionID: String?
        while let event = await iterator.next(isolation: nil) {
            // result の raw は、そこから作った最初の出来事（使用量）に付く
            if let json = event.raw?.json, json["type"] == "result" {
                sessionID = json["session_id"]?.stringValue
            }
            switch event.kind {
            case .messageChunk(let chunk):
                text += chunk.text
                if let session, !interrupted {
                    interrupted = true
                    try await session.interrupt()
                }
            case .turnEnded(_, let reason):
                return (text, sessionID, reason)
            case .terminated(let termination):
                Issue.record("The CLI ended: \(termination)")
                return (text, nil, nil)
            default:
                continue
            }
        }
        return (text, nil, nil)
    }

    /// 検出（T60）。モデルは呼ばない（`--version` と `auth status` だけ）
    @Test func detectsTheInstalledClaude() async throws {
        let detection = await Self.provider.detect()
        #expect(detection.executable != nil)
        #expect(detection.version != nil)
        #expect(detection.login == .loggedIn)
        #expect(detection.isUsable)
    }

    @Test func startTurnInterruptAndResume() async throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = AgentSessionConfig(workingDirectory: directory, model: "haiku")

        let session = try await Self.provider.startSession(config)
        var events = session.events.makeAsyncIterator()
        #expect(!(await session.capabilities.models.isEmpty))

        _ = try await session.prompt([.text("Reply with exactly this text and nothing else: こんにちは、世界")])
        let first = try await Self.readTurn(&events)
        #expect(first.stopReason == .endTurn)
        #expect(first.text.contains("こんにちは"))
        #expect(first.sessionID == session.id.rawValue)

        _ = try await session.prompt([.text("Write the numbers from 1 to 300 in English words, one per line, with no other text.")])
        let interrupted = try await Self.readTurn(&events, interruptingWith: session)
        #expect(interrupted.stopReason == .cancelled)

        _ = try await session.prompt([.text("Reply with exactly: still here")])
        #expect(try await Self.readTurn(&events).stopReason == .endTurn)
        await session.close()

        // 再開しても同じ ID のセッションで、前の会話が続いている
        let resumed = try await Self.provider.resumeSession(session.id, config: config)
        var resumedEvents = resumed.events.makeAsyncIterator()
        _ = try await resumed.prompt([.text("What exact text did you reply in your very first answer? Reply with only that text.")])
        let recalled = try await Self.readTurn(&resumedEvents)
        #expect(recalled.stopReason == .endTurn)
        #expect(recalled.text.contains("こんにちは"))
        #expect(recalled.sessionID == session.id.rawValue)
        await resumed.close()
    }

    /// 計画 3 の D9: `LANG` がない環境でも、日本語の本文とファイル名を扱えるか
    @Test func japaneseWorksWithoutLang() async throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try "りんごとみかん\n".write(to: directory.appending(path: "果物.txt"), atomically: true, encoding: .utf8)

        let base = Self.provider
        let provider = ClaudeCodeProvider(configuration: .init(locate: {
            guard var executable = try await base.configuration.locate() else { return nil }
            executable.environment.removeValues { $0 == "LANG" || $0.hasPrefix("LC_") }
            return executable
        }))
        let session = try await provider.startSession(AgentSessionConfig(workingDirectory: directory, model: "haiku"))
        var events = session.events.makeAsyncIterator()
        _ = try await session.prompt([
            .text("Quote the first line of the referenced file exactly, and nothing else."),
            .reference(FileReference(path: "果物.txt")),
        ])
        let turn = try await Self.readTurn(&events)
        #expect(turn.stopReason == .endTurn)
        #expect(turn.text.contains("りんごとみかん"))
        await session.close()
    }
}
