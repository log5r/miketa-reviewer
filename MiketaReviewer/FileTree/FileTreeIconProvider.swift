import AppKit
import UniformTypeIdentifiers
import WorkspaceKit

/// ファイルツリーのアイコン（仕様 FT-01、設計書 2.5）。
///
/// システムのファイルアイコンを、項目の種類（`UTType`）ごとに 1 回だけ取ってキャッシュする。種類は名前の拡張子と
/// `FileKind` から決め、ディスクは読まない（パスを渡す `NSWorkspace.icon(forFile:)` はディスクを読むので使わない）。
/// 呼ぶのはセルを作るとき（見えている行）だけにする。Finder でフォルダに設定した独自のアイコンは出さない。
final class FileTreeIconProvider {
    private let workspace: NSWorkspace
    /// 種類ごとのアイコン
    private var icons: [UTType: NSImage] = [:]
    /// 拡張子（小文字）とディレクトリかどうかから求めた種類。`UTType(filenameExtension:)` の問い合わせも省く
    private var typesByExtension: [ExtensionKey: UTType] = [:]

    private struct ExtensionKey: Hashable {
        let pathExtension: String
        let isDirectory: Bool
    }

    init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    /// 項目のアイコン。同じ種類には同じオブジェクトを返す
    func icon(for entry: FileEntry) -> NSImage {
        let type = Self.contentType(of: entry, cache: &typesByExtension)
        if let icon = icons[type] {
            return icon
        }
        let icon = workspace.icon(for: type)
        icons[type] = icon
        return icon
    }

    /// 名前のファイルのアイコン（エディタのタブとバイナリの案内。T11）。名前の拡張子から決め、ディスクは読まない
    func icon(forFileNamed name: String) -> NSImage {
        let type = Self.fileType(named: name, cache: &typesByExtension)
        if let icon = icons[type] {
            return icon
        }
        let icon = workspace.icon(for: type)
        icons[type] = icon
        return icon
    }

    /// キャッシュしているアイコンの数（テスト用）
    var cachedIconCount: Int { icons.count }

    /// 項目の種類。リンクは解決先の種類で決める
    static func contentType(of entry: FileEntry) -> UTType {
        var cache: [ExtensionKey: UTType] = [:]
        return contentType(of: entry, cache: &cache)
    }

    private static func contentType(of entry: FileEntry, cache: inout [ExtensionKey: UTType]) -> UTType {
        switch entry.kind {
        case .directory:
            directoryType(named: entry.name, cache: &cache)
        case .file:
            fileType(named: entry.name, cache: &cache)
        case .other:
            .item
        case .symbolicLink(let target):
            switch target.kind {
            case .directory: directoryType(named: entry.name, cache: &cache)
            case .file: fileType(named: entry.name, cache: &cache)
            case .other: .item
            case .unresolved: .symbolicLink
            }
        }
    }

    /// フォルダ。拡張子がパッケージ（`.app`、`.xcodeproj` など）を表すなら、その種類
    private static func directoryType(named name: String, cache: inout [ExtensionKey: UTType]) -> UTType {
        let pathExtension = (name as NSString).pathExtension.lowercased()
        guard !pathExtension.isEmpty else { return .folder }
        let key = ExtensionKey(pathExtension: pathExtension, isDirectory: true)
        if let type = cache[key] { return type }
        let type = UTType(filenameExtension: pathExtension, conformingTo: .directory)
            .flatMap { $0.conforms(to: .package) ? $0 : nil } ?? .folder
        cache[key] = type
        return type
    }

    /// ファイル。拡張子がない（`Makefile`、`.gitignore` など）か知らないものは汎用の書類
    private static func fileType(named name: String, cache: inout [ExtensionKey: UTType]) -> UTType {
        let pathExtension = (name as NSString).pathExtension.lowercased()
        guard !pathExtension.isEmpty else { return .data }
        let key = ExtensionKey(pathExtension: pathExtension, isDirectory: false)
        if let type = cache[key] { return type }
        let type = UTType(filenameExtension: pathExtension, conformingTo: .data) ?? .data
        cache[key] = type
        return type
    }
}
