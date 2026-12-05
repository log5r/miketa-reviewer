import Foundation
import GitKit

/// 開いているタブの保存する状態（仕様 WS-05、設計 7.2）。`window-state.json` の `openDocuments`。
///
/// 読むときはタブごとに確かめ、パスが不正なものとオブジェクトでないもの、同じパスで同じ種類（エディタか差分）の 2 つ目以降を捨てる。
/// プレビューが 2 つ以上あれば、最初のものだけをプレビューにし、残りは固定にする。
public struct OpenDocumentsState: Codable, Sendable, Equatable {
    /// タブの並び（先頭が左）
    public var tabs: [OpenDocumentTabState]
    /// 選択中のタブのパス。どのタブにもないか、選択中のタブがワークスペースの外の差分のタブなら nil
    public var selectedPath: WorkspacePath?
    /// 選択中のタブが差分のタブか（T43。同じパスのエディタのタブと区別する）
    public var selectedIsDiff: Bool
    /// 選択中のタブがワークスペースの外の差分のタブ（T55）なら、そのリポジトリのパス
    public var selectedRepositoryPath: RepoPath?
    /// ターンの差分のタブ（T70）。並びの位置とともに持ち、参照を確かめてから戻す（M12）
    public var turnChanges: [TurnChangeTabState] = []

    private struct TabKey: Hashable {
        var path: WorkspacePath
        var repositoryPath: RepoPath?
        var isDiff: Bool

        init(_ tab: OpenDocumentTabState) {
            path = tab.path
            repositoryPath = tab.repositoryPath
            isDiff = tab.diff != nil
        }
    }

    public init(
        tabs: [OpenDocumentTabState] = [],
        selectedPath: WorkspacePath? = nil,
        selectedIsDiff: Bool = false,
        selectedRepositoryPath: RepoPath? = nil
    ) {
        var seen: Set<TabKey> = []
        var hasPreview = false
        self.tabs = tabs.compactMap { tab in
            guard tab.isValid, seen.insert(TabKey(tab)).inserted else { return nil }
            var tab = tab
            tab.isPreview = tab.isPreview && !hasPreview
            hasPreview = hasPreview || tab.isPreview
            return tab
        }
        let tabs = self.tabs
        let selection: OpenDocumentTabState? = if let selectedRepositoryPath {
            tabs.first { $0.repositoryPath == selectedRepositoryPath }
        } else {
            selectedPath.flatMap { path in
                tabs.first { $0.repositoryPath == nil && $0.path == path && ($0.diff != nil) == selectedIsDiff }
            }
        }
        self.selectedRepositoryPath = selection?.repositoryPath
        self.selectedPath = selection?.repositoryPath == nil ? selection?.path : nil
        self.selectedIsDiff = selection?.diff != nil
    }

    /// `selectedPath`、`selectedIsDiff`、`selectedRepositoryPath` が指すタブの位置
    public var selectedIndex: Int? {
        if let selectedRepositoryPath {
            return tabs.firstIndex { $0.repositoryPath == selectedRepositoryPath }
        }
        return selectedPath.flatMap { path in
            tabs.firstIndex { $0.repositoryPath == nil && $0.path == path && ($0.diff != nil) == selectedIsDiff }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case tabs, selectedPath, selectedIsDiff, selectedRepositoryPath, turnChanges
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tabs = container.decodeLeniently([Lenient<OpenDocumentTabState>].self, forKey: .tabs, default: [])
        let selected = container.decodeLeniently(String?.self, forKey: .selectedPath, default: nil)
        let selectedIsDiff = container.decodeLeniently(Bool.self, forKey: .selectedIsDiff, default: false)
        let selectedRepository = container.decodeLeniently(String?.self, forKey: .selectedRepositoryPath, default: nil)
        self.init(
            tabs: tabs.compactMap(\.value),
            selectedPath: selected.flatMap(WorkspacePath.init),
            selectedIsDiff: selectedIsDiff,
            selectedRepositoryPath: selectedRepository.flatMap(OpenDocumentTabState.repositoryPath(from:))
        )
        turnChanges = container.decodeLeniently([Lenient<TurnChangeTabState>].self, forKey: .turnChanges, default: [])
            .compactMap(\.value)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tabs, forKey: .tabs)
        try container.encodeIfPresent(selectedPath?.description, forKey: .selectedPath)
        if selectedIsDiff {
            try container.encode(selectedIsDiff, forKey: .selectedIsDiff)
        }
        try container.encodeIfPresent(selectedRepositoryPath?.string, forKey: .selectedRepositoryPath)
        if !turnChanges.isEmpty {
            try container.encode(turnChanges, forKey: .turnChanges)
        }
    }
}

/// 1 つのタブの保存する状態
public struct OpenDocumentTabState: Codable, Sendable, Equatable {
    /// ファイルのパス。ワークスペースの外の差分のタブ（T55）では `.root`（書かない）
    public var path: WorkspacePath
    /// プレビュータブか（仕様 ED-10）
    public var isPreview: Bool
    /// カーソルとスクロールの位置。エディタが一度も表示していなければ nil（先頭を表示する）
    public var viewState: TextViewState?
    /// 差分のタブなら比較対象（T43）。エディタのタブは nil
    public var diff: DiffComparison?
    /// ワークスペースの外の差分のタブ（T55）のリポジトリのパス。ほかのタブは nil
    public var repositoryPath: RepoPath?

    public init(path: WorkspacePath, isPreview: Bool = false, viewState: TextViewState? = nil, diff: DiffComparison? = nil) {
        self.path = path
        self.isPreview = isPreview
        self.viewState = viewState
        self.diff = diff
    }

    /// ワークスペースの外の差分のタブ（T55）
    public init(repositoryPath: RepoPath, isPreview: Bool = false, diff: DiffComparison) {
        path = .root
        self.isPreview = isPreview
        self.diff = diff
        self.repositoryPath = repositoryPath
    }

    /// 開いている差分のタブの形。ワークスペースの外ならリポジトリのパス（T55）
    public var diffLocation: DiffTabLocation? {
        guard diff != nil else { return nil }
        return repositoryPath.map(DiffTabLocation.outsideWorkspace) ?? .workspace(path)
    }

    /// 復元できる形か。ワークスペースのタブはルートでないパス、外の差分のタブは保存の形で表せるリポジトリのパスと比較対象を持つ
    var isValid: Bool {
        if let repositoryPath {
            return diff != nil && path.isRoot && Self.repositoryPath(from: repositoryPath.string) == repositoryPath
        }
        return !path.isRoot
    }

    /// 保存したリポジトリのパスを読む。ワークスペースのパスと同じ規則（空でなく、空の要素、`.`、`..`、先頭や末尾の `/`、
    /// NUL を含まない）で確かめる
    static func repositoryPath(from string: String) -> RepoPath? {
        guard let path = WorkspacePath(string), !path.isRoot else { return nil }
        return RepoPath(path.description)
    }

    private enum CodingKeys: String, CodingKey {
        case path, isPreview, viewState, diff, repositoryPath
    }

    /// パスか比較対象（あるとき）が読めなければ投げる（そのタブは捨てられる）。ほかの項目は読めなければ既定値にする。
    /// `repositoryPath` があればワークスペースの外の差分のタブで、比較対象がなければ投げる
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.repositoryPath) {
            guard let repositoryPath = Self.repositoryPath(from: try container.decode(String.self, forKey: .repositoryPath)) else {
                throw DecodingError.dataCorruptedError(forKey: .repositoryPath, in: container, debugDescription: "リポジトリのパスとして不正")
            }
            guard container.contains(.diff) else {
                throw DecodingError.dataCorruptedError(forKey: .diff, in: container, debugDescription: "外のタブに比較対象がない")
            }
            self.repositoryPath = repositoryPath
            path = .root
        } else {
            guard let path = WorkspacePath(try container.decode(String.self, forKey: .path)), !path.isRoot else {
                throw DecodingError.dataCorruptedError(forKey: .path, in: container, debugDescription: "相対パスとして不正")
            }
            self.path = path
        }
        isPreview = container.decodeLeniently(Bool.self, forKey: .isPreview, default: false)
        viewState = container.decodeLeniently(TextViewState?.self, forKey: .viewState, default: nil)
        if container.contains(.diff) {
            guard let comparison = DiffComparison(rawValue: try container.decode(String.self, forKey: .diff)) else {
                throw DecodingError.dataCorruptedError(forKey: .diff, in: container, debugDescription: "比較対象として不正")
            }
            diff = comparison
        } else {
            diff = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let repositoryPath {
            try container.encode(repositoryPath.string, forKey: .repositoryPath)
        } else {
            try container.encode(path.description, forKey: .path)
        }
        try container.encode(isPreview, forKey: .isPreview)
        try container.encodeIfPresent(viewState, forKey: .viewState)
        try container.encodeIfPresent(diff?.rawValue, forKey: .diff)
    }
}

/// エディタのカーソルとスクロールの位置（仕様 WS-05、設計 2.5）
public struct TextViewState: Codable, Sendable, Hashable {
    /// 選択範囲（UTF-16）。開き直すときは本文の長さに収める
    public var selection: Range<Int>
    /// 表示の先頭の行（0 始まり。`LineIndex` の行）
    public var firstVisibleLine: Int

    public init(selection: Range<Int>, firstVisibleLine: Int) {
        self.selection = max(selection.lowerBound, 0)..<max(selection.upperBound, selection.lowerBound, 0)
        self.firstVisibleLine = max(firstVisibleLine, 0)
    }

    private enum CodingKeys: String, CodingKey {
        case selection, firstVisibleLine
    }

    private enum SelectionKeys: String, CodingKey {
        case location, length
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let selection = try? container.nestedContainer(keyedBy: SelectionKeys.self, forKey: .selection)
        let location = max(selection?.decodeLeniently(Int.self, forKey: .location, default: 0) ?? 0, 0)
        let length = max(selection?.decodeLeniently(Int.self, forKey: .length, default: 0) ?? 0, 0)
        self.init(
            selection: location..<(location + length),
            firstVisibleLine: container.decodeLeniently(Int.self, forKey: .firstVisibleLine, default: 0)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var selection = container.nestedContainer(keyedBy: SelectionKeys.self, forKey: .selection)
        try selection.encode(self.selection.lowerBound, forKey: .location)
        try selection.encode(self.selection.count, forKey: .length)
        try container.encode(firstVisibleLine, forKey: .firstVisibleLine)
    }
}

/// 読めない要素を nil にして、配列の全体を捨てずに済ませるための包み
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: any Decoder) {
        value = try? Value(from: decoder)
    }
}

/// ターンの差分のタブ（T70）の保存する状態
public struct TurnChangeTabState: Codable, Sendable, Hashable {
    /// タブの並びの位置（保存したときの）
    public var index: Int
    public var isPreview: Bool
    public var isSelected: Bool
    public var target: TurnChangeTarget
    /// ワークスペースの外のファイルならリポジトリのパス
    public var repositoryPath: RepoPath?
    /// ワークスペースの中のファイルならワークスペースのパス
    public var path: WorkspacePath?

    public init(index: Int, isPreview: Bool, isSelected: Bool, target: TurnChangeTarget, repositoryPath: RepoPath?, path: WorkspacePath?) {
        self.index = index
        self.isPreview = isPreview
        self.isSelected = isSelected
        self.target = target
        self.repositoryPath = repositoryPath
        self.path = path
    }

    /// タブが指すファイル
    public var location: DiffTabLocation {
        if let path, !path.isRoot { .workspace(path) } else { .outsideWorkspace(repositoryPath ?? RepoPath(target.file.path)) }
    }

    private enum CodingKeys: String, CodingKey {
        case index, isPreview, isSelected, target, repositoryPath, path
    }

    /// 比べるものが読めなければ投げる（そのタブは捨てられる）。パスは保存の形で確かめる
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        target = try container.decode(TurnChangeTarget.self, forKey: .target)
        index = container.decodeLeniently(Int.self, forKey: .index, default: 0)
        isPreview = container.decodeLeniently(Bool.self, forKey: .isPreview, default: false)
        isSelected = container.decodeLeniently(Bool.self, forKey: .isSelected, default: false)
        repositoryPath = container.decodeLeniently(String?.self, forKey: .repositoryPath, default: nil)
            .flatMap(OpenDocumentTabState.repositoryPath(from:))
        path = container.decodeLeniently(String?.self, forKey: .path, default: nil)
            .flatMap(WorkspacePath.init).flatMap { $0.isRoot ? nil : $0 }
        guard path != nil || repositoryPath != nil else {
            throw DecodingError.dataCorruptedError(forKey: .path, in: container, debugDescription: "パスがない")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encode(isPreview, forKey: .isPreview)
        if isSelected { try container.encode(isSelected, forKey: .isSelected) }
        try container.encode(target, forKey: .target)
        try container.encodeIfPresent(repositoryPath?.string, forKey: .repositoryPath)
        try container.encodeIfPresent(path?.description, forKey: .path)
    }
}
