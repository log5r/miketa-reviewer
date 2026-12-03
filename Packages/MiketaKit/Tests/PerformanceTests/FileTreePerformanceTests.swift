import Foundation
import LocalHost
import Testing
import WorkspaceKit

/// 10 万ファイルのフォルダでのファイルツリーの初期化の性能（設計書 10.3。仕様 NFR-01、FT-01）。
///
/// `MIKETA_PERF=1 swift test -c release --package-path Packages/MiketaKit --filter PerformanceTests` で動かす。
/// アプリがフォルダを開くときと同じく、`LocalWorkspaceHost` の `WorkspaceSession` を `start()` し（監視を始め、
/// ルートを読み、索引を作り始める）、監視が始まってツリーの読み込みが落ち着くまでを測る。索引の作成は裏で続くので、
/// ツリーの読み込みと CPU と I/O を取り合う（アプリと同じ）。各計測は 5 回の中央値で比べ、毎回セッションを作り直す。
///
/// 形は 2 つ。入れ子（ルートの直下は 21 項目。展開を 3 段復元する）と、ルートの直下に 10 万ファイルを置く最悪の形。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
@MainActor
struct FileTreePerformanceTests {
    /// 入れ子の形の上限（ミリ秒）。仕様に計測値がないので、NFR-01 の「ウィンドウが 1 秒程度で操作可能」の 1 秒にする
    /// （設計書 10.3）
    static let nestedLimit = 1_000.0
    /// ルートの直下に 10 万ファイルを置く形の上限（ミリ秒）。ルートの一覧の読み込みは T08 で測った 10 万ファイルの
    /// 一覧の読み込み（約 1 秒）に当たるので、その 3 倍にする（索引の作成と同じ。設計書 10.3）。計測値は NFR-01 の
    /// 1 秒に近く、並行するほかの計測で揺れる（0.7〜1 秒）
    static let flatLimit = 3_000.0

    @Test func nestedOneHundredThousandFiles() async throws {
        let root = try LargeWorkspace.makeNested(prefix: "FileTreePerformanceTests-nested")
        defer { LargeWorkspace.remove(root) }
        let expanded = ["Mod0", "Mod0/Feat0", "Mod0/Feat0/Sources"].map { WorkspacePath($0)! }

        let (elapsed, tree, stall) = try await measureInitialization(of: root, restoring: expanded)

        #expect(tree.root.children?.count == 21)
        #expect(tree.node(at: WorkspacePath("Mod0/Feat0/Sources")!)?.children?.count == 100)
        print("""
            FileTreePerformanceTests nested \(LargeWorkspace.fileCount) files: \(twoDecimals(elapsed)) ms (limit \(Self.nestedLimit)), \
            longest main actor stall \(twoDecimals(stall)) ms
            """)
        #expect(elapsed <= Self.nestedLimit)
    }

    @Test func flatOneHundredThousandFiles() async throws {
        let root = try LargeWorkspace.makeFlat(prefix: "FileTreePerformanceTests-flat")
        defer { LargeWorkspace.remove(root) }

        let (elapsed, tree, stall) = try await measureInitialization(of: root, restoring: [])

        #expect(tree.root.children?.count == LargeWorkspace.fileCount)
        print("""
            FileTreePerformanceTests flat \(LargeWorkspace.fileCount) files in the root: \(twoDecimals(elapsed)) ms (limit \(Self.flatLimit)), \
            longest main actor stall \(twoDecimals(stall)) ms
            """)
        #expect(elapsed <= Self.flatLimit)
    }

    // MARK: - 補助

    /// セッションを作って始め、監視が始まり、ツリー（ルートと復元した展開）を読み終えるまでの時間の中央値、最後のツリー、
    /// もう 1 回初期化したときにメインアクターが塞がれた最長の時間（ミリ秒）
    private func measureInitialization(
        of root: URL,
        restoring expanded: [WorkspacePath]
    ) async throws -> (Double, FileTree, Double) {
        var session: WorkspaceSession?
        func closeSession() async {
            session?.close()
            await session?.waitUntilClosed()
        }
        let elapsed = try await medianMilliseconds(prepare: {
            await closeSession()
            let host = try LocalWorkspaceHost(folder: root)
            // 文書は開かないので、テキスト文書は作らない
            session = WorkspaceSession(rootURL: host.rootURL, host: host) { _, _ in
                preconditionFailure("このテストは文書を開かない")
            }
            session?.fileTree.restoreExpandedPaths(expanded)
        }) {
            let session = try #require(session)
            session.start()
            while session.watchStatus == .starting {
                try await Task.sleep(for: .milliseconds(1))
            }
            await session.fileTree.waitForPendingLoads()
        }
        let tree = try #require(session?.fileTree)
        #expect(session?.watchStatus == .watching)
        await closeSession()

        // 初期化の間にメインアクターが塞がれた最長の時間の目安（計測するだけで、上限とは比べない）。
        // 1 ミリ秒ごとに起きる Task の、起きた間隔の最大から 1 ミリ秒を引く
        let host = try LocalWorkspaceHost(folder: root)
        let probed = WorkspaceSession(rootURL: host.rootURL, host: host) { _, _ in
            preconditionFailure("このテストは文書を開かない")
        }
        probed.fileTree.restoreExpandedPaths(expanded)
        let stall = MainActorStallProbe()
        stall.start()
        probed.start()
        while probed.watchStatus == .starting {
            try await Task.sleep(for: .milliseconds(1))
        }
        await probed.fileTree.waitForPendingLoads()
        let longest = await stall.stop()
        probed.close()
        await probed.waitUntilClosed()
        return (elapsed, tree, longest)
    }
}

/// メインアクターの上で 1 ミリ秒ごとに起き、起きた間隔の最大を記録する
@MainActor
private final class MainActorStallProbe {
    private var task: Task<Double, Never>?

    func start() {
        task = Task { @MainActor in
            let clock = ContinuousClock()
            var last = clock.now
            var longest = Duration.zero
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1))
                let now = clock.now
                longest = max(longest, now - last - .milliseconds(1))
                last = now
            }
            return Double(longest.components.attoseconds) / 1e15 + Double(longest.components.seconds) * 1e3
        }
    }

    /// 止めて、最長の間隔（ミリ秒）を返す
    func stop() async -> Double {
        task?.cancel()
        return await task?.value ?? 0
    }
}
