import AgentKit
import AppKit
import DiffCore
import Observation
import WorkspaceKit

/// アプリの設定（設計書 2.2、7.1。仕様 SET-02〜SET-05、ED-08）。`AppServices` が 1 つだけ持つ。
///
/// 値は `AppServices.userDefaults` に保存する（`UserDefaults.standard` を直接使わない）。読み込むときと
/// 書き込むときに不正な値を直す。`@Observable` なので、変更は開いているエディタに即時に伝わる（設計書 2.4。
/// エディタは `Observations` で購読する）。
///
/// 項目を足すときは、`Key` に保存先のキーと既定値を、このクラスに `didSet` で保存するプロパティを、
/// `init` に読み込みの 1 行を足し、設計書 7.1 の表に行を足す。設定ウィンドウ（T21）はこのクラスのプロパティを
/// 直接読み書きする。
@MainActor
@Observable
final class AppSettings {
    /// 保存先のキー。名前を変えると以前の値が読めなくなるので変えない
    enum Key {
        static let appearance = "Appearance"
        static let editorFontName = "EditorFontName"
        static let editorFontSize = "EditorFontSize"
        static let editorTabWidth = "EditorTabWidth"
        static let editorWrapsLines = "EditorWrapsLines"
        static let autosavesWhenInactive = "AutosaveWhenInactive"
        static let diffLayout = "DiffDefaultLayout"
        static let diffContextLines = "DiffContextLines"
        static let inlineDiffGranularity = "DiffInlineGranularity"
        static let gitExecutablePath = "GitExecutablePath"
        static let confirmsDiscardingChanges = "GitConfirmsDiscard"
        static let lineStagingOrder = "GitLineStagingOrder"
        static let agentSendKey = "AgentSendKey"
        static let autosavesBeforeAgentMessage = "AutosaveBeforeAgentMessage"
        static let claudeExecutablePath = "AgentClaudeExecutablePath"
        static let agentDefaultMode = "AgentDefaultPermissionMode"
        static let notifiesAgentEvents = "AgentNotifications"
    }

    // MARK: - 一般（SET-02）

    /// 外観（`AppearanceController` が `NSApp.appearance` に当てる）
    var appearance: AppAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: Key.appearance) }
    }

    // MARK: - エディタ（SET-03）

    /// エディタのフォント
    var editorFont: EditorFont {
        didSet {
            let sanitized = editorFont.sanitized
            guard sanitized == editorFont else {
                editorFont = sanitized
                return
            }
            if let name = editorFont.name {
                defaults.set(name, forKey: Key.editorFontName)
            } else {
                defaults.removeObject(forKey: Key.editorFontName)
            }
            defaults.set(Double(editorFont.size), forKey: Key.editorFontSize)
        }
    }

    /// タブ幅（スペースの数）。タブ文字の表示幅と、スペースでインデントする文書で幅が判定できないときの
    /// インデントの幅に使う
    var tabWidth: Int {
        didSet {
            let sanitized = Self.sanitizedTabWidth(tabWidth)
            guard sanitized == tabWidth else {
                tabWidth = sanitized
                return
            }
            defaults.set(tabWidth, forKey: Key.editorTabWidth)
        }
    }

    /// 行を折り返すか（エディタを開いたときの状態）
    var wrapsLines: Bool {
        didSet { defaults.set(wrapsLines, forKey: Key.editorWrapsLines) }
    }

    // MARK: - 保存（ED-08、仕様 7.11）

    /// アプリが非アクティブになったとき、ワークスペースのウィンドウがメインウィンドウでなくなったときに保存するか（T13）
    var autosavesWhenInactive: Bool {
        didSet { defaults.set(autosavesWhenInactive, forKey: Key.autosavesWhenInactive) }
    }

    /// エージェントへ送る前に保存するか（T75。計画 3 の M7）。切ると、未保存の文書があれば送る前に尋ねる
    var autosavesBeforeAgentMessage: Bool {
        didSet { defaults.set(autosavesBeforeAgentMessage, forKey: Key.autosavesBeforeAgentMessage) }
    }

    /// 自動保存の方針（`OpenDocuments.autosave(on:policy:)` に渡す）
    var autosavePolicy: AutosavePolicy {
        AutosavePolicy(savesWhenInactive: autosavesWhenInactive, savesBeforeAgentMessage: autosavesBeforeAgentMessage)
    }

    // MARK: - 差分（SET-04。T52）

    /// 差分ビューの既定のレイアウト。差分のタブが差分ビューを作るときに読む（開いている差分ビューは変えない。設計書 8.2）
    var diffLayout: DiffLayout {
        didSet { defaults.set(diffLayout.storageValue, forKey: Key.diffLayout) }
    }

    /// 変更の前後に見せる、変更のない行の数。開いている差分ビューにも当てる
    var diffContextLines: Int {
        didSet {
            let sanitized = Self.sanitizedDiffContextLines(diffContextLines)
            guard sanitized == diffContextLines else {
                diffContextLines = sanitized
                return
            }
            defaults.set(diffContextLines, forKey: Key.diffContextLines)
        }
    }

    /// 行内差分の粒度。開いている差分ビューにも当てる
    var inlineDiffGranularity: InlineGranularity {
        didSet { defaults.set(inlineDiffGranularity.storageValue, forKey: Key.inlineDiffGranularity) }
    }

    // MARK: - Git（SET-05。T52）

    /// git の実行ファイルの手動指定。nil なら探す（設計書 4.3）。ワークスペースのホストが開くたびに読む
    var gitExecutablePath: URL? {
        didSet {
            let sanitized = gitExecutablePath.flatMap(Self.sanitizedGitExecutablePath)
            guard sanitized == gitExecutablePath else {
                gitExecutablePath = sanitized
                return
            }
            if let gitExecutablePath {
                defaults.set(gitExecutablePath.path(percentEncoded: false), forKey: Key.gitExecutablePath)
            } else {
                defaults.removeObject(forKey: Key.gitExecutablePath)
            }
        }
    }

    /// 変更の破棄（ファイル、ハンク、行）の前に確認するか（計画 2 の K7）。強制プッシュと中止の確認はこの設定によらない
    var confirmsDiscardingChanges: Bool {
        didSet { defaults.set(confirmsDiscardingChanges, forKey: Key.confirmsDiscardingChanges) }
    }

    /// 変更の一部の行だけをステージ・アンステージ・破棄するときの並び（上級者向け。仕様 DF-15）
    var lineStagingOrder: IndexEdit.LineOrder {
        didSet { defaults.set(lineStagingOrder.storageValue, forKey: Key.lineStagingOrder) }
    }

    // MARK: - エージェント（SET-06。T66、T75）

    /// 対話パネルの入力欄で送るキー（AG-04）
    var agentSendKey: AgentSendKey {
        didSet { defaults.set(agentSendKey.rawValue, forKey: Key.agentSendKey) }
    }

    /// `claude` の実行ファイルの手動指定。nil なら探す（設計書 4.3）。ホストが開始と再開のたびに読む
    var claudeExecutablePath: URL? {
        didSet {
            let sanitized = claudeExecutablePath.flatMap(Self.sanitizedExecutablePath)
            guard sanitized == claudeExecutablePath else {
                claudeExecutablePath = sanitized
                return
            }
            if let claudeExecutablePath {
                defaults.set(claudeExecutablePath.path(percentEncoded: false), forKey: Key.claudeExecutablePath)
            } else {
                defaults.removeObject(forKey: Key.claudeExecutablePath)
            }
        }
    }

    /// 新しいセッションと再開したセッションの最初の権限モード（AG-08。計画 3 の Q5）
    var agentDefaultMode: AgentDefaultMode {
        didSet { defaults.set(agentDefaultMode.rawValue, forKey: Key.agentDefaultMode) }
    }

    /// アプリが背面のとき、ターンの終わりと権限要求を通知するか（AG-11）
    var notifiesAgentEvents: Bool {
        didSet { defaults.set(notifiesAgentEvents, forKey: Key.notifiesAgentEvents) }
    }

    // MARK: - 既定値と範囲

    static let defaultTabWidth = 4
    static let tabWidthRange = 1...16
    static let defaultWrapsLines = true
    static let defaultAutosavesWhenInactive = AutosavePolicy.default.savesWhenInactive
    static let defaultDiffLayout = DiffLayout.sideBySide
    static let defaultDiffContextLines = 3
    static let diffContextLinesRange = 0...20
    static let defaultInlineDiffGranularity = InlineGranularity.word
    static let defaultConfirmsDiscardingChanges = true
    static let defaultLineStagingOrder = IndexEdit.LineOrder.paired
    static let defaultAgentSendKey = AgentSendKey.return
    static let defaultAutosavesBeforeAgentMessage = AutosavePolicy.default.savesBeforeAgentMessage
    static let defaultAgentMode = AgentDefaultMode.default
    static let defaultNotifiesAgentEvents = true

    @ObservationIgnored private let defaults: UserDefaults

    init(userDefaults: UserDefaults) {
        defaults = userDefaults
        appearance = userDefaults.string(forKey: Key.appearance).flatMap(AppAppearance.init(rawValue:)) ?? .system
        // フォントが見つからないときは、保存した名前を消さずに既定で使う（フォントが戻れば次の起動で使う。設計書 7.1）
        editorFont = EditorFont(
            name: userDefaults.string(forKey: Key.editorFontName),
            size: (userDefaults.object(forKey: Key.editorFontSize) as? NSNumber).map { CGFloat($0.doubleValue) }
                ?? EditorFont.defaultSize
        ).sanitized
        tabWidth = Self.sanitizedTabWidth(
            (userDefaults.object(forKey: Key.editorTabWidth) as? NSNumber)?.intValue ?? Self.defaultTabWidth
        )
        wrapsLines = (userDefaults.object(forKey: Key.editorWrapsLines) as? NSNumber)?.boolValue
            ?? Self.defaultWrapsLines
        autosavesWhenInactive = (userDefaults.object(forKey: Key.autosavesWhenInactive) as? NSNumber)?.boolValue
            ?? Self.defaultAutosavesWhenInactive
        diffLayout = userDefaults.string(forKey: Key.diffLayout).flatMap(DiffLayout.init(storageValue:))
            ?? Self.defaultDiffLayout
        diffContextLines = Self.sanitizedDiffContextLines(
            (userDefaults.object(forKey: Key.diffContextLines) as? NSNumber)?.intValue ?? Self.defaultDiffContextLines
        )
        inlineDiffGranularity = userDefaults.string(forKey: Key.inlineDiffGranularity).flatMap(InlineGranularity.init(storageValue:))
            ?? Self.defaultInlineDiffGranularity
        // 見つからないときは、保存したパスを消さずに探す（git が戻れば次の起動で使う。設計書 7.1）
        gitExecutablePath = userDefaults.string(forKey: Key.gitExecutablePath)
            .flatMap { Self.sanitizedGitExecutablePath(URL(filePath: $0)) }
        confirmsDiscardingChanges = (userDefaults.object(forKey: Key.confirmsDiscardingChanges) as? NSNumber)?.boolValue
            ?? Self.defaultConfirmsDiscardingChanges
        lineStagingOrder = userDefaults.string(forKey: Key.lineStagingOrder).flatMap(IndexEdit.LineOrder.init(storageValue:))
            ?? Self.defaultLineStagingOrder
        agentSendKey = userDefaults.string(forKey: Key.agentSendKey).flatMap(AgentSendKey.init(rawValue:))
            ?? Self.defaultAgentSendKey
        autosavesBeforeAgentMessage = (userDefaults.object(forKey: Key.autosavesBeforeAgentMessage) as? NSNumber)?.boolValue
            ?? Self.defaultAutosavesBeforeAgentMessage
        // git と同じく、見つからないときは保存したパスを消さずに探す
        claudeExecutablePath = userDefaults.string(forKey: Key.claudeExecutablePath)
            .flatMap { Self.sanitizedExecutablePath(URL(filePath: $0)) }
        // 知らない値と、権限確認を省略するモードは既定にする（Q5）
        agentDefaultMode = userDefaults.string(forKey: Key.agentDefaultMode).flatMap(AgentDefaultMode.init(rawValue:))
            ?? Self.defaultAgentMode
        notifiesAgentEvents = (userDefaults.object(forKey: Key.notifiesAgentEvents) as? NSNumber)?.boolValue
            ?? Self.defaultNotifiesAgentEvents
    }

    /// 範囲外のタブ幅を範囲に収める
    static func sanitizedTabWidth(_ width: Int) -> Int {
        min(max(width, tabWidthRange.lowerBound), tabWidthRange.upperBound)
    }

    /// 範囲外の文脈行数を範囲に収める
    static func sanitizedDiffContextLines(_ lines: Int) -> Int {
        min(max(lines, diffContextLinesRange.lowerBound), diffContextLinesRange.upperBound)
    }

    /// 使える git のパスか（`sanitizedExecutablePath(_:)`）
    static func sanitizedGitExecutablePath(_ url: URL) -> URL? {
        sanitizedExecutablePath(url)
    }

    /// 使える実行ファイルのパスか。絶対パスのファイルの URL で、何かが存在するときだけ（実行できるか、版は探すときに確かめる）。
    /// 使えなければ nil
    static func sanitizedExecutablePath(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(filePath: path, directoryHint: .notDirectory)
    }

    /// エディタが使う値の写し。`Observations` で変化を受け取るのに使う
    var editorSnapshot: EditorSettingsSnapshot {
        EditorSettingsSnapshot(font: editorFont, tabWidth: tabWidth, wrapsLines: wrapsLines)
    }
}

/// 既定の権限モード（T75。AG-08、SET-06。計画 3 の Q5）。値は Claude Code のモードの ID。
/// 権限確認を省略するモード（`auto`、`bypassPermissions`）は、警告なしで有効になるので入れない
nonisolated enum AgentDefaultMode: String, Sendable, CaseIterable {
    case `default`
    case acceptEdits
    case plan
    case dontAsk

    /// CLI に渡すモード
    var modeID: AgentModeID {
        AgentModeID(rawValue: rawValue)
    }
}

/// 外観の設定（SET-02）
nonisolated enum AppAppearance: String, Sendable, CaseIterable {
    /// システムの設定に従う
    case system
    case light
    case dark

    /// `NSApp.appearance` に当てる値。nil ならシステムに従う
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }
}

/// エディタのフォントの設定。名前が nil ならシステムの等幅フォント。
nonisolated struct EditorFont: Sendable, Hashable {
    /// PostScript 名。nil ならシステムの等幅フォント（SF Mono）
    var name: String?
    /// ポイント数
    var size: CGFloat

    static let defaultSize = NSFont.systemFontSize
    static let sizeRange: ClosedRange<CGFloat> = 6...72
    static let `default` = EditorFont(name: nil, size: defaultSize)

    /// フォントパネルで選んだフォントの設定（設計書 2.3）。システムのフォント（名前が `.` で始まる）は名前を保存せず、
    /// システムの等幅フォントにする
    init(chosen font: NSFont) {
        self.init(name: font.fontName, size: font.pointSize)
        self = sanitized
    }

    init(name: String?, size: CGFloat) {
        self.name = name
        self.size = size
    }

    /// 大きさを範囲に収め、使えない名前（空、`.` で始まるシステムのフォント、この Mac にないフォント）を nil にした値
    var sanitized: EditorFont {
        let validSize = size.isFinite ? min(max(size, Self.sizeRange.lowerBound), Self.sizeRange.upperBound) : Self.defaultSize
        let validName = name.flatMap { Self.isUsableName($0) ? $0 : nil }
        return EditorFont(name: validName, size: validSize)
    }

    /// 保存して使える PostScript 名か。システムのフォントの名前（`.` で始まる）は OS の版で変わりうるので保存しない
    static func isUsableName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && NSFont(name: name, size: defaultSize) != nil
    }

    /// 実際に使うフォント。名前のフォントが見つからなければシステムの等幅フォント
    func resolved() -> NSFont {
        if let name, let font = NSFont(name: name, size: size) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// エディタが使う設定の値の写し（`Sendable`）
nonisolated struct EditorSettingsSnapshot: Sendable, Hashable {
    var font: EditorFont
    var tabWidth: Int
    var wrapsLines: Bool
}

// MARK: - 保存する文字列（設計書 7.1）

extension DiffLayout {
    /// UserDefaults に保存する文字列。変えると以前の値が読めなくなるので変えない
    nonisolated var storageValue: String {
        switch self {
        case .sideBySide: "sideBySide"
        case .inline: "inline"
        }
    }

    nonisolated init?(storageValue: String) {
        guard let value = Self.allCases.first(where: { $0.storageValue == storageValue }) else { return nil }
        self = value
    }
}

extension InlineGranularity {
    /// UserDefaults に保存する文字列。変えると以前の値が読めなくなるので変えない
    nonisolated var storageValue: String {
        switch self {
        case .word: "word"
        case .character: "character"
        }
    }

    nonisolated init?(storageValue: String) {
        guard let value = Self.allCases.first(where: { $0.storageValue == storageValue }) else { return nil }
        self = value
    }
}

extension IndexEdit.LineOrder {
    /// UserDefaults に保存する文字列。変えると以前の値が読めなくなるので変えない
    nonisolated var storageValue: String {
        switch self {
        case .paired: "paired"
        case .keptLinesFirst: "keptLinesFirst"
        }
    }

    nonisolated init?(storageValue: String) {
        guard let value = Self.allCases.first(where: { $0.storageValue == storageValue }) else { return nil }
        self = value
    }
}
