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
/// T03 はレイアウト（ナビゲータの種類、分割の幅、サイドバーとインスペクタの開閉）を持つ。
/// ツリーの展開（T08）とタブ、カーソル・スクロールの位置（T11）は、項目として足す。
/// 項目を足すときは、`CodingKeys`、`init(from:)`（`decodeLeniently` で既定値を与える）、`encode(to:)` に足し、
/// 版は上げない（設計書 7.2）。ツリーの選択とスクロール位置は保存しない（WS-05）。
public struct WindowState: PersistedState {
    public static var formatVersion: Int { 1 }

    /// ウィンドウのレイアウト
    public var layout: WindowLayout

    public init() {
        self.init(layout: WindowLayout())
    }

    public init(layout: WindowLayout) {
        self.layout = layout
    }

    private enum CodingKeys: String, CodingKey {
        case layout
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layout = container.decodeLeniently(WindowLayout.self, forKey: .layout, default: WindowLayout())
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(layout, forKey: .layout)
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
