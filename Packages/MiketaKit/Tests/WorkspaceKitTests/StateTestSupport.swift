import Foundation

/// 状態の保存のテストに使う一時ディレクトリ。消えるときに中身ごと消す
final class StateTestDirectory: Sendable {
    /// 正規化していない URL（`/var/folders/…`）
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "WorkspaceKitStateTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String) -> URL {
        url.appending(path: name, directoryHint: .notDirectory)
    }

    func makeDirectory(_ relative: String) throws -> URL {
        let directory = url.appending(path: relative, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: file(name))
    }

    func read(_ name: String) -> String? {
        FileManager.default.contents(atPath: file(name).path(percentEncoded: false)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// ディレクトリの中の名前（並べ替え済み）
    func names(in directory: URL? = nil) -> [String] {
        let path = (directory ?? url).path(percentEncoded: false)
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }
}
