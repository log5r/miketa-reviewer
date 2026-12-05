import Foundation

/// `workspace.json`（設計書 7.1）。元のパス、作成日時、最後に開いた日時
public struct WorkspaceMetadata: PersistedState {
    public static var formatVersion: Int { 1 }

    /// 正規化パス（`WorkspaceID.normalizedPath`）
    public var originalPath: String
    /// 状態を初めて保存した日時
    public var createdAt: Date?
    /// 最後に開いた日時
    public var lastOpenedAt: Date?

    public init() {
        self.init(originalPath: "")
    }

    public init(originalPath: String, createdAt: Date? = nil, lastOpenedAt: Date? = nil) {
        self.originalPath = originalPath
        self.createdAt = createdAt
        self.lastOpenedAt = lastOpenedAt
    }

    private enum CodingKeys: String, CodingKey {
        case originalPath, createdAt, lastOpenedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        originalPath = container.decodeLeniently(String.self, forKey: .originalPath, default: "")
        createdAt = container.decodeLeniently(Date?.self, forKey: .createdAt, default: nil)
        lastOpenedAt = container.decodeLeniently(Date?.self, forKey: .lastOpenedAt, default: nil)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(originalPath, forKey: .originalPath)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(lastOpenedAt, forKey: .lastOpenedAt)
    }
}

/// `window-state.json`（WS-05、設計書 7.1）。
///
/// レイアウト（ナビゲータの種類、分割の幅、サイドバーとインスペクタの開閉。T03）、ツリーの展開状態（T08）、
/// 開いているタブ（並び、選択中のタブ、プレビューか固定か、カーソルとスクロールの位置。T11）、
/// エージェントのセッションの参照（T63）を持つ。
/// 項目を足すときは、`CodingKeys`、`init(from:)`（`decodeLeniently` で既定値を与える）、`encode(to:)` に足し、
/// 版は上げない（設計書 7.2）。ツリーの選択とスクロール位置は保存しない（WS-05）。
public struct WindowState: PersistedState {
    public static var formatVersion: Int { 1 }

    /// ウィンドウのレイアウト
    public var layout: WindowLayout
    /// ファイルツリーの状態（T08）
    public var fileTree: FileTreeState
    /// 開いているタブ（T11）
    public var openDocuments: OpenDocumentsState
    /// エージェントの領域（T63）。今のセッションの参照
    public var agent: AgentAreaState

    public init() {
        self.init(layout: WindowLayout())
    }

    public init(
        layout: WindowLayout,
        fileTree: FileTreeState = FileTreeState(),
        openDocuments: OpenDocumentsState = OpenDocumentsState(),
        agent: AgentAreaState = AgentAreaState()
    ) {
        self.layout = layout
        self.fileTree = fileTree
        self.openDocuments = openDocuments
        self.agent = agent
    }

    private enum CodingKeys: String, CodingKey {
        case layout, fileTree, openDocuments, agent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layout = container.decodeLeniently(WindowLayout.self, forKey: .layout, default: WindowLayout())
        fileTree = container.decodeLeniently(FileTreeState.self, forKey: .fileTree, default: FileTreeState())
        openDocuments = container.decodeLeniently(OpenDocumentsState.self, forKey: .openDocuments, default: OpenDocumentsState())
        agent = container.decodeLeniently(AgentAreaState.self, forKey: .agent, default: AgentAreaState())
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(layout, forKey: .layout)
        try container.encode(fileTree, forKey: .fileTree)
        try container.encode(openDocuments, forKey: .openDocuments)
        try container.encode(agent, forKey: .agent)
    }
}

/// ファイルツリーの状態（WS-05、設計書 7.2）。ツリーの選択とスクロール位置は保存しない
public struct FileTreeState: Codable, Sendable, Equatable {
    /// 展開しているフォルダ（`FileTree.expandedPaths` の写し）。ルートは含まない。
    /// 祖先が折りたたまれているものも含む。存在しなくなったものは、復元した後にモデルが除く
    public var expandedPaths: Set<WorkspacePath>

    public init(expandedPaths: Set<WorkspacePath> = []) {
        self.expandedPaths = expandedPaths.filter { !$0.isRoot }
    }

    private enum CodingKeys: String, CodingKey {
        case expandedPaths
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 要素ごとに確かめ、相対パスとして不正なもの、ルート、文字列でないものを捨てる
        let elements = container.decodeLeniently([LenientWorkspacePath].self, forKey: .expandedPaths, default: [])
        self.init(expandedPaths: Set(elements.compactMap(\.path)))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // 同じ状態から同じファイルができるように、辞書順に並べる
        try container.encode(expandedPaths.map(\.description).sorted(), forKey: .expandedPaths)
    }
}

/// 読めない要素を nil にして、配列の全体を捨てずに済ませるための包み
private struct LenientWorkspacePath: Decodable {
    let path: WorkspacePath?

    init(from decoder: any Decoder) {
        let string = try? decoder.singleValueContainer().decode(String.self)
        path = string.flatMap(WorkspacePath.init).flatMap { $0.isRoot ? nil : $0 }
    }
}

/// ウィンドウのレイアウト。nil の項目は既定のまま開く
public struct WindowLayout: Codable, Sendable, Equatable {
    /// ナビゲータの種類（アプリの `NavigatorID.rawValue`）
    public var selectedNavigator: String?
    /// サイドバー（ナビゲータ）
    public var sidebar: PaneLayout?
    /// インスペクタ。インスペクタのない構成では読み書きしない
    public var inspector: PaneLayout?

    public init(selectedNavigator: String? = nil, sidebar: PaneLayout? = nil, inspector: PaneLayout? = nil) {
        self.selectedNavigator = selectedNavigator
        self.sidebar = sidebar
        self.inspector = inspector
    }

    private enum CodingKeys: String, CodingKey {
        case selectedNavigator, sidebar, inspector
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        selectedNavigator = container.decodeLeniently(String?.self, forKey: .selectedNavigator, default: nil)
        sidebar = container.decodeLeniently(PaneLayout?.self, forKey: .sidebar, default: nil)
        inspector = container.decodeLeniently(PaneLayout?.self, forKey: .inspector, default: nil)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(selectedNavigator, forKey: .selectedNavigator)
        try container.encodeIfPresent(sidebar, forKey: .sidebar)
        try container.encodeIfPresent(inspector, forKey: .inspector)
    }
}

/// 分割の 1 つの領域（サイドバー、インスペクタ）
public struct PaneLayout: Codable, Sendable, Equatable {
    /// 畳んでいるか
    public var isCollapsed: Bool
    /// 幅（ポイント）。畳んでいる間は、畳む前の幅を保つ。nil は既定の幅
    public var width: Double?

    public init(isCollapsed: Bool, width: Double? = nil) {
        self.isCollapsed = isCollapsed
        self.width = width
    }

    private enum CodingKeys: String, CodingKey {
        case isCollapsed, width
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isCollapsed = container.decodeLeniently(Bool.self, forKey: .isCollapsed, default: false)
        width = container.decodeLeniently(Double?.self, forKey: .width, default: nil)
            .flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isCollapsed, forKey: .isCollapsed)
        try container.encodeIfPresent(width, forKey: .width)
    }
}
