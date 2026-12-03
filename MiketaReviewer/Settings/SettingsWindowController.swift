import AppKit
import SwiftUI

/// 設定ウィンドウ（⌘,。仕様 SET-01、設計書 2.3「設定ウィンドウの組み立て」）。
///
/// 標準の設定ウィンドウの体裁（`NSTabViewController` の `tabStyle = .toolbar`、`toolbarStyle = .preference`）で、
/// 各ペインの中身は SwiftUI を `NSHostingController` で載せる。`AppDelegate` が初めて開くときに 1 つだけ作り、
/// 閉じても破棄せず、次に開くときに同じウィンドウを前面に出す。
///
/// - ウィンドウのタイトルは選んだペインの名前（`NSTabViewController` が子のタイトルを伝える）
/// - ペインを選ぶと、左上を保ったまま中身の大きさにウィンドウを合わせる（見えていて、視差効果を減らす設定がオフならアニメーション）
/// - 最後に選んだペインと位置は `AppServices.userDefaults` に保存し、次に開くときに戻す
/// - AppKit の復元の対象にしない（次の起動で開き直さない）
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// UI テストで設定ウィンドウを探すための識別子（NFR-09）
    static let windowIdentifier = "settings-window"

    /// 保存先のキー（設定の項目ではないので `AppSettings` には入れない。設計書 7.1）
    enum DefaultsKey {
        static let selectedPane = "SettingsSelectedPane"
        static let windowFrame = "SettingsWindowFrame"
    }

    let settings: AppSettings
    let tabViewController: SettingsTabViewController
    private let userDefaults: UserDefaults

    /// - Parameter animatesResize: ペインの切り替えで大きさをアニメーションで変えるか（ユニットテストでは偽）
    init(settings: AppSettings, userDefaults: UserDefaults, animatesResize: Bool = true) {
        self.settings = settings
        self.userDefaults = userDefaults
        tabViewController = SettingsTabViewController()
        tabViewController.tabStyle = .toolbar
        tabViewController.animatesResize = animatesResize

        // この初期化子で作ると、ウィンドウのタイトルが中身のコントローラのタイトル（選んだペインの名前）に結び付く
        // （contentViewController を後から設定すると結び付かない）
        let window = NSWindow(contentViewController: tabViewController)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        window.setAccessibilityIdentifier(Self.windowIdentifier)
        super.init(window: window)

        let context = SettingsPaneContext(settings: settings) { [weak self] in
            self?.chooseFont(nil)
        }
        for pane in SettingsPane.allCases {
            let item = NSTabViewItem(viewController: SettingsPaneHostingController(pane: pane, context: context))
            item.identifier = pane.rawValue
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: pane.title)
            tabViewController.addTabViewItem(item)
        }
        let savedPane = userDefaults.string(forKey: DefaultsKey.selectedPane).flatMap(SettingsPane.init(rawValue:)) ?? .general
        tabViewController.selectedTabViewItemIndex = SettingsPane.allCases.firstIndex(of: savedPane) ?? 0
        window.delegate = self
        tabViewController.onSelectPane = { [weak self] pane in
            self?.userDefaults.set(pane.rawValue, forKey: DefaultsKey.selectedPane)
        }

        tabViewController.fitWindowToSelectedPane(animated: false)
        if let descriptor = userDefaults.string(forKey: DefaultsKey.windowFrame) {
            window.setFrame(from: descriptor)
            tabViewController.fitWindowToSelectedPane(animated: false)
        } else {
            window.center()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 選んでいるペイン
    var selectedPane: SettingsPane {
        get { tabViewController.selectedPane ?? .general }
        set {
            guard let index = SettingsPane.allCases.firstIndex(of: newValue) else { return }
            tabViewController.selectedTabViewItemIndex = index
        }
    }

    /// 前面に出す
    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - フォント（SET-03。設計書 2.3）

    /// 「変更…」。今のフォントを選んだ状態で、標準のフォントパネルを出す。パネルの変更はこのコントローラが受ける
    @objc func chooseFont(_ sender: Any?) {
        let manager = NSFontManager.shared
        manager.target = self
        manager.setSelectedFont(settings.editorFont.resolved(), isMultiple: false)
        manager.orderFrontFontPanel(sender)
    }

    /// フォントパネルで書体か大きさが変わった
    @objc func changeFont(_ sender: NSFontManager?) {
        guard let sender else { return }
        applyChosenFont(sender.convert(settings.editorFont.resolved()))
    }

    /// 選んだフォントを設定に入れる。システムの等幅フォントは名前を保存しない（`EditorFont.init(chosen:)`）
    func applyChosenFont(_ font: NSFont) {
        settings.editorFont = EditorFont(chosen: font)
    }

    /// フォントパネルに出す項目（書体、大きさ、コレクション）。色や効果は出さない
    @objc func validModesForFontPanel(_ fontPanel: NSFontPanel) -> NSFontPanel.ModeMask {
        [.face, .size, .collection]
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        saveFrame()
    }

    func windowDidResize(_ notification: Notification) {
        saveFrame()
    }

    /// 閉じたら、フォントパネルの宛先を外してパネルを閉じる（ほかのウィンドウの操作で設定が変わらないように）
    func windowWillClose(_ notification: Notification) {
        saveFrame()
        let manager = NSFontManager.shared
        if manager.target === self {
            manager.target = nil
            if NSFontPanel.sharedFontPanelExists {
                NSFontPanel.shared.orderOut(nil)
            }
        }
    }

    private func saveFrame() {
        guard let window, window.isVisible else { return }
        userDefaults.set(window.frameDescriptor, forKey: DefaultsKey.windowFrame)
    }
}

/// 設定ウィンドウのペインを切り替える（設計書 2.3）。選んだペインに合わせて、左上を保ったままウィンドウの大きさを変える。
///
/// ペインの `NSHostingController` の `sizingOptions` は空にする（`.preferredContentSize` を含めると、`NSTabViewController` が
/// ウィンドウの大きさをアニメーションなしで変える。実機、macOS 27.2）。
final class SettingsTabViewController: NSTabViewController {
    /// 大きさをアニメーションで変えるか（ユニットテストでは偽）
    var animatesResize = true
    /// ペインを選んだ（最後に選んだペインの保存に使う）
    var onSelectPane: ((SettingsPane) -> Void)?

    /// 選んでいるペイン
    var selectedPane: SettingsPane? {
        guard tabViewItems.indices.contains(selectedTabViewItemIndex) else { return nil }
        return (tabViewItems[selectedTabViewItemIndex].identifier as? String).flatMap(SettingsPane.init(rawValue:))
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let pane = (tabViewItem?.identifier as? String).flatMap(SettingsPane.init(rawValue:)) else { return }
        onSelectPane?(pane)
        fitWindowToSelectedPane(animated: true)
    }

    /// ウィンドウの中身の大きさを、選んでいるペインの理想の大きさにする。左上は動かさない
    func fitWindowToSelectedPane(animated: Bool) {
        guard isViewLoaded, let window = view.window, let contentView = window.contentView,
              let pane = tabViewItems[safe: selectedTabViewItemIndex]?.viewController as? SettingsPaneHostingController
        else { return }
        let size = pane.idealContentSize
        let current = window.frame
        let width = current.width + (size.width - contentView.frame.width)
        let height = current.height + (size.height - contentView.frame.height)
        let frame = NSRect(x: current.minX, y: current.maxY - height, width: width, height: height)
        guard frame != current else { return }
        let animate = animated && animatesResize && window.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: window.isVisible, animate: animate)
    }
}

/// ペインの中身（SwiftUI）を載せる
final class SettingsPaneHostingController: NSHostingController<AnyView> {
    let pane: SettingsPane

    init(pane: SettingsPane, context: SettingsPaneContext) {
        self.pane = pane
        super.init(rootView: pane.makeContentView(context: context))
        // ウィンドウの大きさは SettingsTabViewController が決める
        sizingOptions = []
        title = pane.title
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 中身の理想の大きさ。同じビューを入れた計測用のビューで求める（このコントローラのビューは大きさの制約を持たない）
    var idealContentSize: NSSize {
        NSHostingView(rootView: rootView).fittingSize
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
