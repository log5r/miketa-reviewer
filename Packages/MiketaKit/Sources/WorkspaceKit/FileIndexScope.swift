import Foundation

/// ファイル名の索引（クイックオープン）の対象の規則（仕様 NAV-01、設計 2.5）。規則はここの 1 か所にまとめる。
///
/// フェーズ 1 は、`.git` と固定の除外ディレクトリ（`node_modules`、`.build`、`DerivedData`）を除いた全ファイル。
/// 除外ディレクトリは、どの階層にあっても中に入らない。ドットファイルは含める。対象は通常のファイルと、
/// ファイルを指すシンボリックリンク（ツリーから開けるものと同じ。設計 2.5）。ディレクトリへのリンクはたどらない
/// （`FileListing.walk` がたどらないので、リンクの先は索引に入らず、循環もしない）。
///
/// フェーズ 2 で、Git リポジトリでは git の一覧（追跡中と、無視されていない未追跡のファイル）に切り替える。
/// そのときは一覧の出どころ（`walk` の代わり）を差し替え、本型の規則は git の一覧を使わないときに残す。
public struct FileIndexScope: Sendable, Hashable {
    /// 中に入らないディレクトリの名前。どの階層でも同じ
    public let excludedDirectoryNames: Set<String>

    public init(excludedDirectoryNames: Set<String>) {
        self.excludedDirectoryNames = excludedDirectoryNames
    }

    /// 既定の規則（NAV-01）
    public static let `default` = FileIndexScope(
        excludedDirectoryNames: [FileEventClassifier.gitDirectoryName, "node_modules", ".build", "DerivedData"]
    )

    /// 項目の種類が索引の対象か（通常のファイルと、ファイルを指すリンク）。親の階層は見ない
    public func includesKind(_ kind: FileKind) -> Bool {
        switch kind {
        case .file: true
        case .symbolicLink(let target): target.kind == .file
        case .directory, .other: false
        }
    }

    /// 走査で中に入るディレクトリか（名前が除外ディレクトリでない）
    public func descendsInto(directoryNamed name: String) -> Bool {
        !excludedDirectoryNames.contains(name)
    }

    /// `path` が除外ディレクトリの中にあるか。最後の要素は見ない（ディレクトリかどうかは項目を確かめるまで分からない）
    public func isInsideExcludedDirectory(_ path: WorkspacePath) -> Bool {
        path.components.dropLast().contains { excludedDirectoryNames.contains($0) }
    }

    /// `entry` が索引の対象か（種類と、除外ディレクトリの中にないこと）
    public func includes(_ entry: FileEntry) -> Bool {
        includesKind(entry.kind) && !isInsideExcludedDirectory(entry.path)
    }
}
