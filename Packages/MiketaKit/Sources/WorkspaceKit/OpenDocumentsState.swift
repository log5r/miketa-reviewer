import Foundation

/// 開いているタブの保存する状態（仕様 WS-05、設計 7.2）。`window-state.json` の `openDocuments`。
///
/// 読むときはタブごとに確かめ、パスが不正なものとオブジェクトでないもの、同じパスで同じ種類（エディタか差分）の 2 つ目以降を捨てる。
/// プレビューが 2 つ以上あれば、最初のものだけをプレビューにし、残りは固定にする。
public struct OpenDocumentsState: Codable, Sendable, Equatable {
    /// タブの並び（先頭が左）
    public var tabs: [OpenDocumentTabState]
    /// 選択中のタブのパス。どのタブにもなければ nil
    public var selectedPath: WorkspacePath?
    /// 選択中のタブが差分のタブか（T43。同じパスのエディタのタブと区別する）
    public var selectedIsDiff: Bool

    private struct TabKey: Hashable {
        var path: WorkspacePath
        var isDiff: Bool
    }

    public init(tabs: [OpenDocumentTabState] = [], selectedPath: WorkspacePath? = nil, selectedIsDiff: Bool = false) {
        var seen: Set<TabKey> = []
        var hasPreview = false
        self.tabs = tabs.compactMap { tab in
            guard !tab.path.isRoot, seen.insert(TabKey(path: tab.path, isDiff: tab.diff != nil)).inserted else { return nil }
            var tab = tab
            tab.isPreview = tab.isPreview && !hasPreview
            hasPreview = hasPreview || tab.isPreview
            return tab
        }
        let tabs = self.tabs
        let selection = selectedPath.flatMap { path in tabs.first { $0.path == path && ($0.diff != nil) == selectedIsDiff } }
        self.selectedPath = selection?.path
        self.selectedIsDiff = selection?.diff != nil
    }

    private enum CodingKeys: String, CodingKey {
        case tabs, selectedPath, selectedIsDiff
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tabs = container.decodeLeniently([Lenient<OpenDocumentTabState>].self, forKey: .tabs, default: [])
        let selected = container.decodeLeniently(String?.self, forKey: .selectedPath, default: nil)
        let selectedIsDiff = container.decodeLeniently(Bool.self, forKey: .selectedIsDiff, default: false)
        self.init(tabs: tabs.compactMap(\.value), selectedPath: selected.flatMap(WorkspacePath.init), selectedIsDiff: selectedIsDiff)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tabs, forKey: .tabs)
        try container.encodeIfPresent(selectedPath?.description, forKey: .selectedPath)
        if selectedIsDiff {
            try container.encode(selectedIsDiff, forKey: .selectedIsDiff)
        }
    }
}

/// 1 つのタブの保存する状態
public struct OpenDocumentTabState: Codable, Sendable, Equatable {
    /// ファイルのパス
    public var path: WorkspacePath
    /// プレビュータブか（仕様 ED-10）
    public var isPreview: Bool
    /// カーソルとスクロールの位置。エディタが一度も表示していなければ nil（先頭を表示する）
    public var viewState: TextViewState?
    /// 差分のタブなら比較対象（T43）。エディタのタブは nil
    public var diff: DiffComparison?

    public init(path: WorkspacePath, isPreview: Bool = false, viewState: TextViewState? = nil, diff: DiffComparison? = nil) {
        self.path = path
        self.isPreview = isPreview
        self.viewState = viewState
        self.diff = diff
    }

    private enum CodingKeys: String, CodingKey {
        case path, isPreview, viewState, diff
    }

    /// パスか比較対象（あるとき）が読めなければ投げる（そのタブは捨てられる）。ほかの項目は読めなければ既定値にする
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let path = WorkspacePath(try container.decode(String.self, forKey: .path)), !path.isRoot else {
            throw DecodingError.dataCorruptedError(forKey: .path, in: container, debugDescription: "相対パスとして不正")
        }
        self.path = path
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
        try container.encode(path.description, forKey: .path)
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
