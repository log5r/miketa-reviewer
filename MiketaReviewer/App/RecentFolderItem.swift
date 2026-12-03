import AppKit

/// 最近のフォルダの 1 項目の表示（ファイル > 最近使った項目を開く、ウェルカムウィンドウ。設計書 2.2）。
struct RecentFolderItem: Identifiable, Equatable {
    /// フォルダの URL
    let url: URL
    /// フォルダの表示名（Finder と同じ名前）
    let name: String
    /// 表示名が重なるときに添える親フォルダの表示名。重ならなければ nil
    let parentName: String?
    /// ホームを `~` にしたパス
    let abbreviatedPath: String

    var id: String {
        url.path(percentEncoded: false)
    }

    /// メニューの項目の名前。表示名が重なるときは親フォルダの名前を添える
    var menuTitle: String {
        guard let parentName else { return name }
        return String(localized: "\(name) — \(parentName)", comment: "Recent folder menu item when two folders have the same name. The arguments are the folder name and its parent folder name")
    }

    /// フォルダのアイコン
    func icon(size: CGFloat) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
        image.size = NSSize(width: size, height: size)
        return image
    }

    /// 記録した一覧から、表示する項目を作る。
    ///
    /// 存在しないフォルダ（消した、外部ボリュームが外れている、フォルダでなくなった）は出さない。記録からは消さないので、
    /// ボリュームを戻せばまた出る。同じフォルダが重なっていれば、新しいほうだけを出す。
    static func items(
        from urls: [URL],
        isExistingFolder: @MainActor (URL) -> Bool = RecentFolderItem.isExistingFolder,
        displayName: @MainActor (URL) -> String = RecentFolderItem.displayName,
        homeDirectory: String = NSHomeDirectory()
    ) -> [RecentFolderItem] {
        var seen = Set<String>()
        let folders = urls.filter { url in
            guard url.isFileURL, seen.insert(InMemoryRecentFolderStore.comparisonKey(of: url)).inserted else { return false }
            return isExistingFolder(url)
        }
        let names = folders.map(displayName)
        var nameCounts: [String: Int] = [:]
        for name in names {
            nameCounts[name, default: 0] += 1
        }
        return zip(folders, names).map { url, name in
            let isAmbiguous = nameCounts[name, default: 0] > 1
            return RecentFolderItem(
                url: url,
                name: name,
                parentName: isAmbiguous ? displayName(url.deletingLastPathComponent()) : nil,
                abbreviatedPath: abbreviate(url.path(percentEncoded: false), homeDirectory: homeDirectory)
            )
        }
    }

    /// `url` が存在するフォルダか（シンボリックリンクはたどる）
    static func isExistingFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Finder と同じ表示名
    static func displayName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path(percentEncoded: false))
    }

    /// ホームの下なら `~` で始め、末尾のスラッシュを除く
    static func abbreviate(_ path: String, homeDirectory: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let home = homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
        guard !home.isEmpty else { return trimmed }
        if trimmed == home { return "~" }
        if trimmed.hasPrefix(home + "/") { return "~" + trimmed.dropFirst(home.count) }
        return trimmed
    }
}
