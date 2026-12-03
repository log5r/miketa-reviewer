import Darwin
import Foundation

/// 性能テストで使う、10 万ファイルの一時のワークスペース（設計書 10.3）。
///
/// `NSTemporaryDirectory()` の中に作る。作ったテストが終わりに `remove(_:)` で消す。ファイルの中身は空にする。
enum LargeWorkspace {
    static let fileCount = 100_000

    /// 10 万ファイルを 20 × 50 のディレクトリに 100 ずつ置く。名前はよくある Swift のファイル名に似せる。
    /// 除外するディレクトリ（`node_modules` に 1 万ファイル）も置く。ルートの直下は `Mod0`〜`Mod19` と `node_modules`
    static func makeNested(prefix: String) throws -> URL {
        let root = try makeRoot(prefix: prefix)
        let kinds = ["View", "ViewModel", "Controller", "Store", "Tests", "Model", "Service", "Cell", "Helper", "Router"]
        let features = ["Settings", "Feature", "Profile", "Search", "Editor", "Session", "Account", "Timeline", "Upload", "Inbox"]
        var created = 0
        for module in 0..<20 {
            for feature in 0..<50 {
                let directory = root.appending(path: "Mod\(module)/Feat\(feature)/Sources", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for file in 0..<100 {
                    let name = "\(features[(feature + file) % features.count])\(file)\(kinds[file % kinds.count]).swift"
                    try touch(directory.appending(path: name).path(percentEncoded: false))
                    created += 1
                }
            }
        }
        precondition(created == fileCount)
        for package in 0..<100 {
            let directory = root.appending(path: "node_modules/pkg\(package)/lib", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in 0..<100 {
                try touch(directory.appending(path: "index\(file).js").path(percentEncoded: false))
            }
        }
        return root
    }

    /// 10 万ファイルをルートの直下に置く（ツリーの最悪の形。開いた時点でルートの 10 万項目を読み、並べる）
    static func makeFlat(prefix: String) throws -> URL {
        let root = try makeRoot(prefix: prefix)
        for file in 0..<fileCount {
            try touch(root.appending(path: "file\(file).txt").path(percentEncoded: false))
        }
        return root
    }

    static func remove(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }

    private static func makeRoot(prefix: String) throws -> URL {
        let root = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func touch(_ path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
    }
}

/// 5 回測った中央値（ミリ秒）。`prepare` は毎回の計測の前に呼び、時間に含めない
func medianMilliseconds(
    prepare: () async throws -> Void = {},
    _ body: () async throws -> Void
) async throws -> Double {
    let clock = ContinuousClock()
    var samples: [Double] = []
    for _ in 0..<5 {
        try await prepare()
        let start = clock.now
        try await body()
        let elapsed = clock.now - start
        samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
    }
    return samples.sorted()[samples.count / 2]
}

/// 小数点以下 2 桁の文字列
func twoDecimals(_ value: Double) -> String {
    String(format: "%.2f", value)
}
