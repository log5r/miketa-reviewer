import AppKit
import WorkspaceKit

/// ツールバーの Git の項目の中身（T48。設計書 2.3 の「ブランチピッカーとリモート操作」）。モデルから作る値
nonisolated struct SourceControlToolbarState: Equatable {
    /// ボタンの項目
    struct Button: Equatable {
        var title: String
        /// 読み上げの値（ブランチ名、数）。ラベルはツールバーが項目の名前で置き換えるので、値で伝える（設計書 2.3）
        var accessibilityValue: String?
        var help: String
        var isEnabled: Bool
    }

    /// 項目を出すか（読み込み済みのときだけ）
    var isVisible: Bool
    var branch: Button
    var fetch: Button
    var pull: Button
    var push: Button
    /// 進捗の文字。リモート操作の最中でなければ nil
    var activity: String?

    /// - Parameter isBusy: ウィンドウがほかの Git の操作（シートの途中など）を進めている
    @MainActor
    static func make(repository: RepositoryState, remote: RemoteOperations, isBusy: Bool) -> SourceControlToolbarState {
        let isVisible = if case .loaded = repository { true } else { false }
        func blocker(_ command: SourceControlCommand) -> SourceControlBlocker? {
            remote.blocker(for: command) ?? (isBusy ? .busy : nil)
        }
        func button(_ command: SourceControlCommand, title: String, value: String?) -> Button {
            let blocker = blocker(command)
            return Button(
                title: title, accessibilityValue: value,
                help: SourceControlPresentation.help(for: command, blocker: blocker), isEnabled: blocker == nil
            )
        }
        let behind = SourceControlPresentation.behindCount(for: repository)
        let ahead = SourceControlPresentation.aheadCount(for: repository)
        return SourceControlToolbarState(
            isVisible: isVisible,
            branch: button(
                .switchBranch, title: SourceControlPresentation.pickerTitle(for: repository),
                value: SourceControlPresentation.pickerAccessibilityValue(for: repository)
            ),
            fetch: button(.fetch, title: "", value: nil),
            pull: button(.pull, title: SourceControlPresentation.countTitle(behind), value: SourceControlPresentation.pullAccessibilityValue(behind: behind)),
            push: button(.push, title: SourceControlPresentation.countTitle(ahead), value: SourceControlPresentation.pushAccessibilityValue(ahead: ahead)),
            activity: isVisible ? SourceControlPresentation.status(for: remote.activity) : nil
        )
    }
}

/// ツールバーの Git の項目（T48。仕様 3.1、GIT-05〜GIT-08、NFR-09）。
///
/// 左から、リモート操作の進捗、ブランチピッカー、フェッチ、プル（behind の数）、プッシュ（ahead の数）。
/// ビューの項目は AppKit が自動で検証しないので、ウィンドウがモデルを購読して `applySourceControl(_:)` で当てる。
/// リポジトリを読み込んでいないときは隠す（`isHidden`。設計書 2.3）
extension WorkspaceToolbar {
    static let remoteActivityItemIdentifier = NSToolbarItem.Identifier("remoteActivity")
    static let branchPickerItemIdentifier = NSToolbarItem.Identifier("branchPicker")
    static let fetchItemIdentifier = NSToolbarItem.Identifier("fetch")
    static let pullItemIdentifier = NSToolbarItem.Identifier("pull")
    static let pushItemIdentifier = NSToolbarItem.Identifier("push")

    /// 状態の表示のうち Git の項目（並びの順）
    static let sourceControlItemIdentifiers = [
        remoteActivityItemIdentifier, branchPickerItemIdentifier, fetchItemIdentifier, pullItemIdentifier, pushItemIdentifier,
    ]

    /// UI テストで探すための識別子（NFR-09）
    enum SourceControlIdentifier {
        static let branchPicker = "toolbar-branch-picker"
        static let fetch = "toolbar-fetch"
        static let pull = "toolbar-pull"
        static let push = "toolbar-push"
        static let activity = "toolbar-git-activity"
        static let activityStatus = "toolbar-git-status"
        static let stop = "toolbar-git-stop"
    }

    /// Git の項目を作る。Git の項目でなければ nil
    func makeSourceControlItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch identifier {
        case Self.remoteActivityItemIdentifier:
            Self.makeActivityItem()
        case Self.branchPickerItemIdentifier:
            makeBranchPickerItem()
        case Self.fetchItemIdentifier:
            Self.makeRemoteButtonItem(
                identifier, title: SourceControlPresentation.fetch, symbol: "arrow.triangle.2.circlepath",
                action: #selector(WorkspaceWindowController.fetchFromRemote(_:)), accessibilityIdentifier: SourceControlIdentifier.fetch
            )
        case Self.pullItemIdentifier:
            Self.makeRemoteButtonItem(
                identifier, title: SourceControlPresentation.pull, symbol: "arrow.down",
                action: #selector(WorkspaceWindowController.pullFromRemote(_:)), accessibilityIdentifier: SourceControlIdentifier.pull
            )
        case Self.pushItemIdentifier:
            Self.makeRemoteButtonItem(
                identifier, title: SourceControlPresentation.push, symbol: "arrow.up",
                action: #selector(WorkspaceWindowController.pushToRemote(_:)), accessibilityIdentifier: SourceControlIdentifier.push
            )
        default:
            nil
        }
    }

    /// ツールバーに入っている項目。まだ入っていなければ nil
    func sourceControlItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        toolbar.items.first { $0.itemIdentifier == identifier }
    }

    /// ブランチピッカーのボタン
    var branchPopUp: NSPopUpButton? {
        sourceControlItem(Self.branchPickerItemIdentifier)?.view as? NSPopUpButton
    }

    /// 中身を当てる。ウィンドウがモデルの変化のたびに呼ぶ
    func applySourceControl(_ state: SourceControlToolbarState) {
        sourceControlState = state
        for identifier in Self.sourceControlItemIdentifiers {
            if let item = sourceControlItem(identifier) {
                Self.apply(state, to: item)
            }
        }
    }

    /// Git の項目 1 つに中身を当てる。ツールバーに入る直前の項目にも使う（`toolbarWillAddItem(_:)`）
    static func apply(_ state: SourceControlToolbarState, to item: NSToolbarItem) {
        switch item.itemIdentifier {
        case remoteActivityItemIdentifier:
            item.isHidden = state.activity == nil
            (item.view as? RemoteActivityView)?.setStatus(state.activity)
        case branchPickerItemIdentifier:
            item.isHidden = !state.isVisible
            if let popUp = item.view as? NSPopUpButton {
                apply(state.branch, to: popUp, item: item)
                setPickerTitle(state.branch.title, of: popUp)
            }
        case fetchItemIdentifier, pullItemIdentifier, pushItemIdentifier:
            item.isHidden = !state.isVisible
            let button = switch item.itemIdentifier {
            case fetchItemIdentifier: state.fetch
            case pullItemIdentifier: state.pull
            default: state.push
            }
            guard let view = item.view as? NSButton else { return }
            apply(button, to: view, item: item)
            view.title = button.title
            view.imagePosition = button.title.isEmpty ? .imageOnly : .imageLeading
            item.menuFormRepresentation?.isEnabled = button.isEnabled
        default:
            break
        }
    }

    private static func apply(_ button: SourceControlToolbarState.Button, to control: NSControl, item: NSToolbarItem) {
        control.isEnabled = button.isEnabled
        control.toolTip = button.help
        control.setAccessibilityValue(button.accessibilityValue)
        control.setAccessibilityHelp(button.help)
        item.toolTip = button.help
    }

    /// ピッカーの見出し（プルダウンの最初の項目）を当てる
    static func setPickerTitle(_ title: String, of popUp: NSPopUpButton) {
        guard let menu = popUp.menu else { return }
        if menu.items.isEmpty {
            menu.addItem(NSMenuItem(title: "", action: nil, keyEquivalent: ""))
        }
        let titleItem = menu.items[0]
        titleItem.title = title
        titleItem.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        popUp.synchronizeTitleAndSelectedItem()
    }

    // MARK: - 項目を作る

    /// ブランチピッカー。プルダウンの `NSPopUpButton` で、メニューは開くたびにウィンドウが作り直す（`branchMenuDelegate`）
    private func makeBranchPickerItem() -> NSToolbarItem {
        let popUp = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 140, height: 28), pullsDown: true)
        popUp.bezelStyle = .toolbar
        popUp.imagePosition = .imageLeading
        (popUp.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        popUp.menu?.delegate = branchMenuDelegate
        popUp.setAccessibilityLabel(SourceControlPresentation.branchPicker)
        popUp.setAccessibilityIdentifier(SourceControlIdentifier.branchPicker)
        Self.setPickerTitle(sourceControlState?.branch.title ?? "", of: popUp)

        let item = NSToolbarItem(itemIdentifier: Self.branchPickerItemIdentifier)
        item.view = popUp
        item.label = SourceControlPresentation.branchPicker
        item.paletteLabel = SourceControlPresentation.branchPicker
        item.visibilityPriority = .high
        item.isHidden = true
        return item
    }

    /// フェッチ・プル・プッシュのボタン。数（ahead/behind）を文字で添える。押すとメニューと同じセレクタを送る
    private static func makeRemoteButtonItem(
        _ identifier: NSToolbarItem.Identifier, title: String, symbol: String, action: Selector, accessibilityIdentifier: String
    ) -> NSToolbarItem {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage()
        let button = NSButton(title: "", image: image, target: nil, action: action)
        button.bezelStyle = .toolbar
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel(title)
        button.setAccessibilityIdentifier(accessibilityIdentifier)

        let item = NSToolbarItem(itemIdentifier: identifier)
        item.view = button
        item.label = title
        item.paletteLabel = title
        item.menuFormRepresentation = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.isHidden = true
        return item
    }

    /// リモート操作の進捗。最中だけ出す
    private static func makeActivityItem() -> NSToolbarItem {
        let view = RemoteActivityView()
        let item = NSToolbarItem(itemIdentifier: remoteActivityItemIdentifier)
        item.view = view
        item.label = SourceControlPresentation.activityLabel
        item.paletteLabel = SourceControlPresentation.activityLabel
        item.visibilityPriority = .high
        item.isHidden = true
        return item
    }
}

/// リモート操作の進捗の項目のビュー。回る印、段階と割合の文字、中止のボタン（T48）
final class RemoteActivityView: NSStackView {
    let progress = NSProgressIndicator()
    let statusLabel = NSTextField(labelWithString: "")
    let stopButton: NSButton

    override init(frame frameRect: NSRect) {
        let image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: SourceControlPresentation.stop) ?? NSImage()
        stopButton = NSButton(image: image, target: nil, action: #selector(WorkspaceWindowController.cancelRemoteOperation(_:)))
        super.init(frame: frameRect)
        orientation = .horizontal
        spacing = 6
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(SourceControlPresentation.activityLabel)
        setAccessibilityIdentifier(WorkspaceToolbar.SourceControlIdentifier.activity)

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setAccessibilityIdentifier(WorkspaceToolbar.SourceControlIdentifier.activityStatus)
        statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        stopButton.isBordered = false
        stopButton.toolTip = SourceControlPresentation.stop
        stopButton.setAccessibilityLabel(SourceControlPresentation.stop)
        stopButton.setAccessibilityIdentifier(WorkspaceToolbar.SourceControlIdentifier.stop)
        addArrangedSubview(progress)
        addArrangedSubview(statusLabel)
        addArrangedSubview(stopButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 文字を当てる。nil なら止める
    func setStatus(_ status: String?) {
        statusLabel.stringValue = status ?? ""
        setAccessibilityValue(status)
        if status == nil {
            progress.stopAnimation(nil)
        } else {
            progress.startAnimation(nil)
        }
    }
}
