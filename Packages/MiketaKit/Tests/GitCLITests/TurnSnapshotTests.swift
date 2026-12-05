import Foundation
@testable import GitCLI
import GitKit
import ProcessKit
import Testing

/// ターンのスナップショットの記録、比較、一覧（T61。設計書 5.4。仕様 RV-01、NFR-07、NFR-15）
struct TurnSnapshotTests {
    private static let session = SnapshotScope.session("3f1c6b2e-6a4d-4e0f-9d1e-2b7c8a9d0e11")

    /// 変更を `[種類 旧パス→新パス]` の文字列にする（比べやすくする）
    private func summary(_ changes: [TreeChange]) -> [String] {
        changes.map { change in
            let kind = switch change.kind {
            case .added: "A"
            case .deleted: "D"
            case .modified: "M"
            case .renamed: "R"
            case .copied: "C"
            case .typeChanged: "T"
            case .unmerged: "U"
            }
            return change.oldPath == change.newPath
                ? "\(kind) \(change.newPath.string)"
                : "\(kind) \(change.oldPath.string)->\(change.newPath.string)"
        }.sorted()
    }

    @Test func turnChangesIncludeAddsDeletesEditsRenamesAndModes() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("edit.txt", "one\n")
            try repository.write("remove.txt", "bye\n")
            try repository.write("script.sh", "echo hi\n")
            try repository.write("rename-me.txt", String(repeating: "same content line\n", count: 20))
            try await repository.git(["add", "."])
            try await repository.git(["commit", "-q", "-m", "base"])
            // 開始時に未追跡のファイル
            try repository.write("draft.txt", "draft\n")
            try repository.write("scratch.txt", "scratch\n")
            let store = try #require(try await repository.open())

            let start = try await store.record(.turnStart, scope: Self.session)

            // エージェントのターン
            try repository.write("edit.txt", "two\n")
            try FileManager.default.removeItem(at: repository.url.appending(path: "remove.txt"))
            try repository.write("added.txt", "new\n")
            try FileManager.default.moveItem(
                at: repository.url.appending(path: "rename-me.txt"),
                to: repository.url.appending(path: "renamed.txt")
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: repository.url.appending(path: "script.sh").path(percentEncoded: false)
            )
            try repository.write("draft.txt", "draft, edited\n")
            try FileManager.default.removeItem(at: repository.url.appending(path: "scratch.txt"))

            let end = try await store.record(.turnEnd, scope: Self.session)
            let changes = try await store.changes(from: start, to: end)
            #expect(summary(changes) == [
                "A added.txt",
                "D remove.txt",
                "D scratch.txt",
                "M draft.txt",
                "M edit.txt",
                "M script.sh",
                "R rename-me.txt->renamed.txt",
            ])
            let mode = try #require(changes.first { $0.newPath.string == "script.sh" })
            #expect(mode.oldMode == .regular)
            #expect(mode.newMode == .executable)
            #expect(changes.first { $0.kind == .renamed }?.similarity == 100)
        }
    }

    /// 人間のステージとコミットは作業ツリーを変えないので、比較に出ない。HEAD の変化は分かる
    @Test func humanStagingAndCommitsDoNotShowAndHeadChangeIsVisible() async throws {
        try await TemporaryRepository.with { repository in
            try repository.write("a.txt", "a\n")
            let store = try #require(try await repository.open())
            let start = try await store.record(.turnStart, scope: Self.session)

            try await repository.git(["add", "a.txt"])
            try await repository.git(["commit", "-q", "-m", "human commit"])
            let end = try await store.record(.turnEnd, scope: Self.session)

            #expect(try await store.changes(from: start, to: end).isEmpty)
            let head = try await repository.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(end.head?.hex == head)
            #expect(start.head != end.head)
            #expect(start.head != nil)
        }
    }

    /// 最初のコミットの前でも記録して比べられる。HEAD は nil
    @Test func worksBeforeTheFirstCommit() async throws {
        try await TemporaryRepository.with(initialCommit: false) { repository in
            try repository.write("first.txt", "1\n")
            let store = try #require(try await repository.open())
            let start = try await store.record(.turnStart, scope: Self.session)
            try repository.write("second.txt", "2\n")
            let end = try await store.record(.turnEnd, scope: Self.session)
            #expect(start.head == nil)
            #expect(end.head == nil)
            #expect(summary(try await store.changes(from: start, to: end)) == ["A second.txt"])
        }
    }

    /// 連番は範囲ごとに振る。一覧は参照から読み直し、記録したときと同じものを返す
    @Test func numbersArePerScopeAndListReadsBack() async throws {
        try await TemporaryRepository.with { repository in
            let other = SnapshotScope.session("other-session")
            let store = try #require(try await repository.open())
            let local = try await store.record(.preDiscard, scope: .local)
            let start = try await store.record(.turnStart, scope: Self.session)
            let otherStart = try await store.record(.turnStart, scope: other)
            // 大きな未追跡ファイルは除かれ、一覧の trailer から読み直せる
            try repository.write("big \"name\".bin", Data(count: Int(GitSnapshotStore.Configuration.defaultUntrackedSizeLimit) + 1))
            let end = try await store.record(.turnEnd, scope: Self.session)

            #expect(local.refName == "refs/miketa/main/local/000001-pre-discard")
            #expect(start.refName == "refs/miketa/main/\(Self.session.component)/000001-turn-start")
            #expect(end.refName == "refs/miketa/main/\(Self.session.component)/000002-turn-end")
            #expect(otherStart.refName == "refs/miketa/main/other-session/000001-turn-start")
            #expect(end.excluded.count == 1)

            #expect(try await store.list(scope: Self.session) == [start, end])
            #expect(try await store.list(scope: other) == [otherStart])
            #expect(try await store.list(scope: .local) == [local])
            #expect(try await store.list(scope: .session("unused")).isEmpty)
        }
    }

    @Test(arguments: ["", "local", "../x", "a/b", "a b", ".hidden", "x.lock", "a..b"])
    func invalidScopesAreRejected(id: String) async throws {
        try await TemporaryRepository.with { repository in
            let store = try #require(try await repository.open())
            await #expect(throws: SnapshotError.invalidScope(.session(id))) {
                _ = try await store.record(.turnStart, scope: .session(id))
            }
            #expect(try await repository.git(["for-each-ref", "refs/miketa/"]).isEmpty)
        }
    }

    @Test func excludedPathsRoundTripThroughTheMessage() {
        let paths = ["plain.bin", "with space.bin", "quote\"d.bin", "back\\slash", "tab\tname", "日本語.bin"]
        let excluded = paths.enumerated().map { index, path in
            SnapshotExclusion(
                path: RepoPath(path),
                reason: index.isMultiple(of: 2) ? .tooLarge(size: Int64(index) * 1000) : .nestedRepository
            )
        } + [SnapshotExclusion(path: RepoPath(bytes: [0x66, 0xFF, 0x0A]), reason: .nestedRepository)]
        let message = GitSnapshotStore.message(kind: .turnEnd, scope: Self.session, mergeHead: nil, excluded: excluded)
        #expect(GitSnapshotStore.exclusions(inMessage: message) == excluded)
    }
}
