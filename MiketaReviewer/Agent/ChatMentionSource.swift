import AgentKit
import AppKit
import WorkspaceKit

/// 入力欄のメンションの補完と解決（設計書 2.3 の「エージェントの対話パネル」。AG-05、FT-07、NAV-01。T66）。
///
/// 補完の候補はファイル名の索引（クイックオープンと同じ）で探し、一致したファイルの親のフォルダも候補にする。
/// パスがファイルかフォルダかは、ワークスペースのルートからディスクを見て決める。
@MainActor
final class ChatMentionSource {
    /// 補完の候補の数の上限
    static let completionLimit = 20

    let rootURL: URL
    private let locations: FileLocationResolver
    private let search: @MainActor (String, Int) async -> [WorkspacePath]

    /// - Parameter search: ファイル名の索引の検索（`FileNameIndex.search(_:limit:)`）で一致したパス（順位の順）。
    ///   失敗とキャンセルは空にする
    init(rootURL: URL, search: @escaping @MainActor (String, Int) async -> [WorkspacePath]) {
        self.rootURL = rootURL
        locations = FileLocationResolver(rootURL: rootURL)
        self.search = search
    }

    convenience init(session: WorkspaceSession) {
        let index = session.fileIndex
        self.init(rootURL: session.rootURL) { query, limit in
            ((try? await index.search(query, limit: limit)) ?? []).map(\.path)
        }
    }

    // MARK: - 解決

    /// ルートからの相対パスがフォルダなら真、ファイルなら偽、ないかワークスペースの外なら nil
    func resolve(_ path: String) -> Bool? {
        guard let workspacePath = WorkspacePath(path), !workspacePath.isRoot else { return nil }
        var isDirectory: ObjCBool = false
        let url = rootURL.appending(path: workspacePath.description, directoryHint: .inferFromPath)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue
    }

    /// 入力欄の本文を送る内容にする
    func contents(of text: String) -> [PromptContent] {
        PromptMentions.contents(of: text, resolve: resolve)
    }

    /// ワークスペースのパスの参照。ないものは nil
    func reference(for path: WorkspacePath, lines: ClosedRange<Int>? = nil) -> FileReference? {
        guard let isDirectory = resolve(path.description) else { return nil }
        return FileReference(path: path.description, lines: isDirectory ? nil : lines, isDirectory: isDirectory)
    }

    // MARK: - ドラッグ（FT-07）

    /// ドラッグとペーストボードの中の参照。ツリーの項目（アプリ専用の型）を先に読み、なければファイル URL のうち
    /// ワークスペースの中のものを読む。ワークスペースの外とないものは除く（空なら受け付けない）。ツリーの項目は、元の
    /// ルートがこのワークスペースのものだけを受け付ける（ほかのウィンドウのツリーからのドラッグを、このワークスペースの
    /// 同じ相対パスのファイルにしない）
    func references(in pasteboard: NSPasteboard) -> [FileReference] {
        let treeItems = FileTreePasteboard.draggedItems(in: pasteboard)
        let paths = treeItems.isEmpty
            ? FileTreePasteboard.fileURLs(in: pasteboard).compactMap { locations.workspacePath(for: $0.path(percentEncoded: false)) }
            : treeItems.compactMap { item in item.rootPath.map(locations.isRoot) == true ? item.path : nil }
        return paths.compactMap { reference(for: $0) }
    }

    // MARK: - 補完（NAV-01）

    /// `query`（`@` の後に書いた文字）の補完の候補（`@` の後に入れる文字列）。一致したファイルを順位の順に並べ、
    /// その後に、名前に `query` を含む親のフォルダを並べる
    func completions(for query: String) async -> [String] {
        guard !query.isEmpty else { return [] }
        let matches = await search(query, Self.completionLimit)
        var items = matches.map { PromptMentions.completionText(path: $0.description, isDirectory: false) }
        var folders: [String] = []
        let needle = query.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        for match in matches {
            // 表示の形（NFC）でなく、保存された名前の形のパスで入れる
            let directory = match.components.dropLast().joined(separator: "/")
            guard !directory.isEmpty, !folders.contains(directory) else { continue }
            let name = match.components.dropLast().last ?? ""
            if !needle.isEmpty, name.lowercased().contains(needle) || directory.lowercased().hasPrefix(needle) {
                folders.append(directory)
            }
        }
        items += folders.map { PromptMentions.completionText(path: $0, isDirectory: true) }
        return items
    }
}
