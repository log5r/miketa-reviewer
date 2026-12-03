import GitKit
import Testing

/// 進捗の行の読み取りと、push 先のリモートの選び方（T39。設計書 5.1。仕様 GIT-06、GIT-08）
struct RemoteProgressTests {
    @Test func parsesPercentages() throws {
        let receiving = try #require(RemoteProgress(parsing: "Receiving objects:  45% (9/20), 1.00 KiB | 1.00 MiB/s\r"))
        #expect(receiving.line == "Receiving objects:  45% (9/20), 1.00 KiB | 1.00 MiB/s")
        #expect(receiving.phase == "Receiving objects")
        #expect(receiving.fraction == 0.45)

        let remote = try #require(RemoteProgress(parsing: "remote: Counting objects: 100% (5/5), done.        "))
        #expect(remote.line == "remote: Counting objects: 100% (5/5), done.")
        #expect(remote.phase == "Counting objects")
        #expect(remote.fraction == 1)
    }

    @Test func linesWithoutPercentageKeepOnlyText() throws {
        for text in ["remote: Enumerating objects: 5, done.", "To ../remote.git", "Done", "hint: ratio: 150%", "Odd: 12 %"] {
            let progress = try #require(RemoteProgress(parsing: text))
            #expect(progress.line == text)
            #expect(progress.phase == nil, "\(text)")
            #expect(progress.fraction == nil, "\(text)")
        }
        #expect(RemoteProgress(parsing: "") == nil)
        #expect(RemoteProgress(parsing: "   \r") == nil)
    }

    @Test func defaultPushRemote() {
        #expect(GitRemotes.defaultPushRemote(among: []) == nil)
        #expect(GitRemotes.defaultPushRemote(among: ["upstream"]) == "upstream")
        #expect(GitRemotes.defaultPushRemote(among: ["fork", "origin"]) == "origin")
        #expect(GitRemotes.defaultPushRemote(among: ["fork", "upstream"]) == nil)
    }
}
