import AppKit
import os

/// 最近のフォルダの読み書き（WS-01、WS-04。設計書 2.2）。
///
/// 通常は `NSDocumentController` の最近使った項目に読み書きする（`SystemRecentFolderStore`）。
/// テストではユーザーの最近使った項目に触れないよう、ファイル（UI テスト）かメモリ（ユニットテストのホスト）に差し替える
/// （`AppLaunchConfiguration.makeRecentFolderStore()`、設計書 10.2）。
protocol RecentFolderStore: AnyObject {
    /// 記録したフォルダ（新しい順）。存在しなくなったフォルダを含みうる
    var folderURLs: [URL] { get }
    /// `url` のフォルダを一覧の先頭に記録する。既にあれば先頭に移す
    func noteFolder(_ url: URL)
    /// 一覧を空にする
    func clear()
}

/// ユーザーの最近使った項目（`NSDocumentController`）に読み書きする。
///
/// NSDocument を使わないアプリでもフォルダを記録でき、起動をまたいで残る。消えたフォルダは、次に読んだときに
/// 一覧から外れる（実機、macOS 27.2。設計書 2.2）。一覧の数の上限はシステム設定に従う。
final class SystemRecentFolderStore: RecentFolderStore {
    private let controller: NSDocumentController

    init(controller: NSDocumentController = .shared) {
        self.controller = controller
    }

    var folderURLs: [URL] {
        controller.recentDocumentURLs
    }

    func noteFolder(_ url: URL) {
        controller.noteNewRecentDocumentURL(url)
    }

    func clear() {
        controller.clearRecentDocuments(nil)
    }
}

/// メモリの上だけの一覧。ユニットテストのホストで使い、ファイルの一覧（`FileRecentFolderStore`）の中身にもなる。
final class InMemoryRecentFolderStore: RecentFolderStore {
    /// 一覧に残す数（`NSDocumentController` の既定と同じ）
    static let defaultMaximumCount = 10

    private(set) var folderURLs: [URL]
    let maximumCount: Int

    init(folderURLs: [URL] = [], maximumCount: Int = InMemoryRecentFolderStore.defaultMaximumCount) {
        self.maximumCount = maximumCount
        self.folderURLs = []
        // 読み込んだ一覧にも、重複と数の上限の規則を当てる（古いものから順に記録し直す）
        for url in folderURLs.reversed() {
            noteFolder(url)
        }
    }

    func noteFolder(_ url: URL) {
        let key = Self.comparisonKey(of: url)
        folderURLs.removeAll { Self.comparisonKey(of: $0) == key }
        folderURLs.insert(URL(filePath: key, directoryHint: .isDirectory), at: 0)
        if folderURLs.count > maximumCount {
            folderURLs.removeLast(folderURLs.count - maximumCount)
        }
    }

    func clear() {
        folderURLs.removeAll()
    }

    /// 同じフォルダかを比べるためのパス。末尾のスラッシュを除く。
    /// 記録するのは開いたときに解決済みのパス（`WorkspaceFolder.url`）なので、リンクの解決はしない
    static func comparisonKey(of url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// ファイルに読み書きする一覧（DEBUG の起動引数 `-MiketaRecentFoldersFile`。設計書 10.2）。
///
/// 中身はフォルダの絶対パスの JSON の配列（新しい順）。ファイルがないか読めなければ、空の一覧から始める。
/// UI テストは、このファイルに一覧を書いてからアプリを起動する。
final class FileRecentFolderStore: RecentFolderStore {
    let fileURL: URL
    private let list: InMemoryRecentFolderStore
    private static let logger = Logger(subsystem: AppLog.subsystem, category: "App.recentFolders")

    init(fileURL: URL, maximumCount: Int = InMemoryRecentFolderStore.defaultMaximumCount) {
        self.fileURL = fileURL
        list = InMemoryRecentFolderStore(folderURLs: Self.read(from: fileURL), maximumCount: maximumCount)
    }

    var folderURLs: [URL] {
        list.folderURLs
    }

    func noteFolder(_ url: URL) {
        list.noteFolder(url)
        write()
    }

    func clear() {
        list.clear()
        write()
    }

    private static func read(from fileURL: URL) -> [URL] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        do {
            let paths = try JSONDecoder().decode([String].self, from: data)
            return paths.filter { $0.hasPrefix("/") }.map { URL(filePath: $0, directoryHint: .isDirectory) }
        } catch {
            logger.error("Ignored an unreadable recent folders file: \(String(describing: error), privacy: .private)")
            return []
        }
    }

    private func write() {
        let paths = list.folderURLs.map(InMemoryRecentFolderStore.comparisonKey(of:))
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            try encoder.encode(paths).write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Could not write the recent folders file: \(String(describing: error), privacy: .private)")
        }
    }
}
