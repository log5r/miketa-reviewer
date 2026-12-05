import AppKit
import WorkspaceKit

/// ツールバーのエージェントの項目の状態（T74。仕様 3.1。設計書 2.3）。純粋な値
enum AgentToolbarStatus: Equatable {
    case idle
    case working
    case awaitingPermission

    /// パネルの状態から作る。セッションがない、エージェントを使えない、制限モードなら nil（項目を隠す）
    static func make(state: AgentPanelState, hasSession: Bool, hasPendingPermission: Bool) -> AgentToolbarStatus? {
        guard hasSession, state.banner != .unavailable, state.banner != .restricted else { return nil }
        if hasPendingPermission { return .awaitingPermission }
        return state.isBusy ? .working : .idle
    }

    /// ボタンの文字。読み上げの値にも使う
    var title: String {
        switch self {
        case .idle: String(localized: "Idle", comment: "Toolbar item showing that the agent is waiting for a message")
        case .working: String(localized: "Working", comment: "Toolbar item showing that the agent is working on a turn")
        case .awaitingPermission:
            String(localized: "Needs Permission", comment: "Toolbar item showing that the agent is waiting for a permission answer")
        }
    }

    /// 記号（色だけに頼らない。NFR-09）
    var symbolName: String {
        switch self {
        case .idle: "circle"
        case .working: "ellipsis.circle"
        case .awaitingPermission: "exclamationmark.bubble"
        }
    }

    /// ヘルプタグ
    var help: String {
        switch self {
        case .idle:
            String(localized: "The agent is idle. Click to show the agent panel.", comment: "Tooltip of the agent toolbar item while idle")
        case .working:
            String(localized: "The agent is working. Click to show the agent panel.", comment: "Tooltip of the agent toolbar item while working")
        case .awaitingPermission:
            String(
                localized: "The agent is waiting for your permission. Click to show the agent panel.",
                comment: "Tooltip of the agent toolbar item while a permission request is pending"
            )
        }
    }
}

/// ツールバーのエージェントの項目（T74）。ウィンドウがパネルのモデルを購読して `applyAgentStatus(_:)` で当てる
extension WorkspaceToolbar {
    static let agentStatusItemIdentifier = NSToolbarItem.Identifier("agentStatus")
    /// UI テストで探すための識別子（NFR-09）
    static let agentStatusAccessibilityIdentifier = "toolbar-agent-status"

    static var agentStatusLabel: String {
        String(localized: "Agent", comment: "Name of the toolbar item that shows the agent's status")
    }

    /// エージェントの項目。ツールバーにまだ入っていなければ nil
    var agentStatusItem: NSToolbarItem? {
        toolbar.items.first { $0.itemIdentifier == Self.agentStatusItemIdentifier }
    }

    /// 状態を当てる。nil なら隠す
    func applyAgentStatus(_ status: AgentToolbarStatus?) {
        agentStatus = status
        guard let item = agentStatusItem else { return }
        Self.apply(status, to: item)
    }

    static func apply(_ status: AgentToolbarStatus?, to item: NSToolbarItem) {
        item.isHidden = status == nil
        guard let status, let button = item.view as? NSButton else { return }
        button.title = status.title
        button.image = NSImage(systemSymbolName: status.symbolName, accessibilityDescription: nil)
        button.toolTip = status.help
        button.setAccessibilityValue(status.title)
        item.toolTip = status.help
    }

    /// 記号と文字のボタン。押すと対話パネルを出す。作った時点では隠しておき、ウィンドウが状態を当ててから出す
    static func makeAgentStatusItem() -> NSToolbarItem {
        let label = agentStatusLabel
        let button = NSButton(
            title: AgentToolbarStatus.idle.title,
            image: NSImage(systemSymbolName: AgentToolbarStatus.idle.symbolName, accessibilityDescription: nil) ?? NSImage(),
            target: nil,
            action: #selector(WorkspaceWindowController.showAgentPanelFromToolbar(_:))
        )
        button.bezelStyle = .toolbar
        button.imagePosition = .imageLeading
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(agentStatusAccessibilityIdentifier)

        let item = NSToolbarItem(itemIdentifier: agentStatusItemIdentifier)
        item.view = button
        item.label = label
        item.paletteLabel = label
        item.menuFormRepresentation = NSMenuItem(
            title: label, action: #selector(WorkspaceWindowController.showAgentPanelFromToolbar(_:)), keyEquivalent: ""
        )
        item.isHidden = true
        return item
    }
}
