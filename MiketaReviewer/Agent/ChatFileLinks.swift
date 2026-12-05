import AppKit
import WorkspaceKit

/// 会話の中のファイルの参照をリンクにする（設計書 2.3 の「エージェントの対話パネル」。AG-12、計画 3 の T65）。
///
/// 参照の検出とワークスペースのパスへの変換は `FileLocationResolver` が行い、ここはファイルがあるかを確かめて
/// リンクの属性を付ける。ワークスペースの外（M15）と、ないファイルはリンクにしない。リンクの値はファイルの URL で、
/// 押されたら `location(forLink:)` で参照に戻す。
nonisolated struct ChatFileLinks: Sendable {
    let resolver: FileLocationResolver
    /// ファイル（ディレクトリでない）があるか
    let fileExists: @Sendable (WorkspacePath) -> Bool

    init(resolver: FileLocationResolver, fileExists: @escaping @Sendable (WorkspacePath) -> Bool) {
        self.resolver = resolver
        self.fileExists = fileExists
    }

    /// ディスクのファイルを確かめる
    init(rootURL: URL) {
        let resolver = FileLocationResolver(rootURL: rootURL)
        self.init(resolver: resolver) { path in
            var isDirectory: ObjCBool = false
            let url = rootURL.appending(path: path.description, directoryHint: .notDirectory)
            return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    }

    /// 参照のリンク。ファイルがなければ nil
    func linkURL(for reference: FileLocation) -> URL? {
        fileExists(reference.path) ? resolver.linkURL(for: reference) : nil
    }

    /// リンクの値（URL か文字列）を参照に戻す。ワークスペースのファイルを指さなければ nil
    func location(forLink link: Any) -> FileLocation? {
        let url: URL? = switch link {
        case let url as URL: url
        case let string as String: URL(string: string)
        default: nil
        }
        guard let url, let reference = resolver.location(fromLink: url), fileExists(reference.path) else { return nil }
        return reference
    }

    /// 本文の参照をリンクにする。
    ///
    /// - Markdown のリンクのうち、行き先がファイル（スキームなし、`file`）のものは、ワークスペースのあるファイルなら
    ///   参照のリンクに直し、そうでなければリンクを外す。ほかのスキーム（`https` など）はそのままにする
    /// - リンクでない部分の `path:line` などを探してリンクにする。`excluding`（コードブロック）の中は探さない
    func apply(to text: NSMutableAttributedString, excluding excluded: [NSRange] = []) {
        let whole = NSRange(location: 0, length: text.length)
        var linked: [NSRange] = []
        text.enumerateAttribute(.link, in: whole) { value, range, _ in
            guard let value else { return }
            let url: URL? = (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
            guard let url, url.scheme == nil || url.scheme == "file" else {
                linked.append(range)
                return
            }
            if let reference = resolver.location(fromLink: url), let link = linkURL(for: reference) {
                text.addAttribute(.link, value: link, range: range)
                linked.append(range)
            } else {
                text.removeAttribute(.link, range: range)
            }
        }
        let skipped = excluded + linked
        for match in resolver.locations(in: text.string)
        where !skipped.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
            if let link = linkURL(for: match.location) {
                text.addAttribute(.link, value: link, range: match.range)
            }
        }
    }
}
