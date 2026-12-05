import AgentKit
import Foundation

/// 対話パネルの権限モード、モデル、推論の強さの選択（設計書 2.3。AG-08、AG-09、AG-28。T67）。
///
/// 候補はセッションの能力（`AgentCapabilities`）から作り、プロバイダの種類では分けない。純粋な値で、ビューに依存しない
struct AgentControlsState: Equatable {
    /// 選択の候補
    struct Item: Equatable {
        var id: String
        var title: String
        /// 選ぶ前に警告が要る（権限確認を省略するモード。M9）
        var needsWarning = false
    }

    /// 今の値が分からない（CLI が報告していない）ときに、先頭に足して選ぶ「既定」の項目の ID。選んでも何も送らない
    static let unknownID = ""

    /// 1 つの選択（ポップアップボタン 1 つ）
    struct Choice: Equatable {
        /// 候補。空なら出さない
        var items: [Item] = []
        /// 今の値。候補にない値は先頭に足して選ぶ。分からなければ `unknownID`（先頭の「既定」）
        var selected: String?

        /// CLI に渡す今の値。分からなければ nil（候補の先頭を今の値とみなさない）
        var knownSelection: String? {
            selected == AgentControlsState.unknownID ? nil : selected
        }
        /// 今切り替えられるか
        var isEnabled = false

        var isHidden: Bool { items.isEmpty }
    }

    var mode = Choice()
    var model = Choice()
    var effort = Choice()

    /// - Parameters:
    ///   - capabilities: 動いているセッションの能力。nil なら（セッションがない、終わった）どれも出さない
    ///   - isTurnActive: ターン（送信の最中を含む）の間は切り替えない（CLI が切り替えを受けるのはターンの外。設計書 6.6）
    init(capabilities: AgentCapabilities?, isTurnActive: Bool) {
        guard let capabilities else { return }
        let idle = !isTurnActive
        mode = Self.choice(
            capabilities.modes.map { Item(id: $0.id.rawValue, title: AgentStrings.modeName($0.id, name: $0.name), needsWarning: $0.skipsPermissionPrompts) },
            selected: capabilities.currentMode?.rawValue,
            unknownTitle: { AgentStrings.modeName(AgentModeID(rawValue: $0), name: nil) },
            isEnabled: capabilities.canSwitchMode && idle
        )
        model = Self.choice(
            capabilities.models.map { Item(id: $0.id.rawValue, title: $0.name ?? $0.id.rawValue) },
            selected: capabilities.currentModel?.rawValue,
            unknownTitle: { $0 },
            isEnabled: capabilities.canSwitchModel && idle
        )
        // 推論の強さの候補は、今のモデルのもの
        let current = capabilities.models.first { $0.id == capabilities.currentModel }
        effort = Self.choice(
            (current?.efforts ?? []).map { Item(id: $0.rawValue, title: Self.effortTitle($0)) },
            selected: capabilities.currentEffort?.rawValue,
            unknownTitle: { Self.effortTitle(ReasoningEffort(rawValue: $0)) },
            isEnabled: capabilities.canChangeEffortDuringSession && capabilities.canSwitchModel && idle
        )
    }

    init() {}

    private static func choice(_ items: [Item], selected: String?, unknownTitle: (String) -> String, isEnabled: Bool) -> Choice {
        guard !items.isEmpty else { return Choice() }
        var items = items
        if let selected, !items.contains(where: { $0.id == selected }) {
            items.insert(Item(id: selected, title: unknownTitle(selected)), at: 0)
        }
        // 今の値が分からなければ、候補の先頭を選んだように見せない（その値を選んでも送らず、モデルを変えるときに
        // その値を渡してしまうため）。「既定」を先頭に足して選ぶ
        guard let selected else {
            items.insert(Item(id: unknownID, title: AgentStrings.defaultChoice), at: 0)
            return Choice(items: items, selected: unknownID, isEnabled: isEnabled)
        }
        return Choice(items: items, selected: selected, isEnabled: isEnabled && items.count > 1)
    }

    /// 推論の強さの表示名。CLI の値（`low`、`medium`、`high` など）の先頭を大文字にする
    static func effortTitle(_ effort: ReasoningEffort) -> String {
        effort.rawValue.prefix(1).uppercased() + effort.rawValue.dropFirst()
    }
}

/// 権限要求の行のボタン（AG-06。T67）
enum PermissionChoice: Hashable, CaseIterable {
    case allowOnce
    case allowAlways
    case deny

    /// 要求に出すボタン。「常に許可」は CLI が選択肢に含めたときだけ（Claude Code では `permission_suggestions` があるとき）
    static func choices(for request: PermissionRequest) -> [PermissionChoice] {
        request.options.contains(.allowAlways) ? [.allowOnce, .allowAlways, .deny] : [.allowOnce, .deny]
    }

    /// 応答。拒否の理由は空白だけなら付けない。「常に」の範囲はセッションの間（M9）
    func decision(reason: String? = nil) -> PermissionDecision {
        switch self {
        case .allowOnce:
            return .allowOnce
        case .allowAlways:
            return .allow(always: true, revisedEdit: nil)
        case .deny:
            let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .reject(always: false, reason: trimmed.isEmpty ? nil : trimmed)
        }
    }

    var title: String {
        switch self {
        case .allowOnce: AgentStrings.allowOnce
        case .allowAlways: AgentStrings.allowAlways
        case .deny: AgentStrings.deny
        }
    }
}
