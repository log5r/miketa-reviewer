import Foundation

/// 一覧の 1 項目（設計 3.5）。並べ替えと表示対象の規則はモデルが持つ。
public struct FileEntry: Sendable, Hashable {
    public var path: WorkspacePath
    public var kind: FileKind
    /// 通常のファイルだけが持つ
    public var stamp: FileStamp?

    public init(path: WorkspacePath, kind: FileKind, stamp: FileStamp? = nil) {
        self.path = path
        self.kind = kind
        self.stamp = stamp
    }

    /// 項目の名前（パスの最後の要素）
    public var name: String { path.name }
}

/// 項目の種類
public enum FileKind: Sendable, Hashable {
    case file
    case directory
    /// FIFO、ソケット、デバイス
    case other
    case symbolicLink(SymbolicLinkTarget)
}

/// シンボリックリンクの解決先
public struct SymbolicLinkTarget: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case file, directory, other
        /// 壊れたリンクと循環するリンク
        case unresolved
    }

    public var kind: Kind
    /// 解決先がワークスペース内なら、その実体のパス
    public var pathInWorkspace: WorkspacePath?

    public init(kind: Kind, pathInWorkspace: WorkspacePath? = nil) {
        self.kind = kind
        self.pathInWorkspace = pathInWorkspace
    }
}

/// 読み込んだ内容と、同じ時点のスタンプ
public struct FileContents: Sendable {
    public var data: Data
    public var stamp: FileStamp

    public init(data: Data, stamp: FileStamp) {
        self.data = data
        self.stamp = stamp
    }
}

/// 書き込みの前提
public enum WritePrecondition: Sendable, Hashable {
    /// 無条件に置き換える。なければ作る
    case none
    /// 存在しないときだけ作る。あれば `WorkspaceError.itemExists`
    case absent
    /// ディスクのスタンプがこれと同じときだけ置き換える。違えば `WorkspaceError.modifiedOnDisk`
    case unchanged(FileStamp)
}

/// 名前変更・移動の結果。開いている文書のパスの付け替えに使う（設計 3.4、3.5）。
public struct PathMove: Sendable, Hashable {
    public var source: WorkspacePath
    public var destination: WorkspacePath

    public init(source: WorkspacePath, destination: WorkspacePath) {
        self.source = source
        self.destination = destination
    }

    /// `path` が `source` 自身か配下なら移動後のパス。ほかは nil
    public func relocated(_ path: WorkspacePath) -> WorkspacePath? {
        path.replacingPrefix(source, with: destination)
    }
}
