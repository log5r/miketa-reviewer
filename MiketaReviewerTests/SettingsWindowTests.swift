import AgentKit
import AppKit
import Foundation
import SwiftUI
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 条件が成り立つまで、メインアクターを譲りながら待つ。上限は譲る回数で決め、実時間に依存しない
/// （設定の変化は `Observations` で、メインアクターの次の周回以降に届く）
@MainActor
func yieldUntil(
    maxYields: Int = 10_000,
    _ condition: () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    for _ in 0..<maxYields {
        if condition() { return }
        await Task.yield()
    }
    if !condition() {
        Issue.record("条件が \(maxYields) 回譲っても成り立たない", sourceLocation: sourceLocation)
    }
}

/// 設定ウィンドウ（T21。仕様 SET-01、設計書 2.3）。画面には出さない。
@MainActor
struct SettingsWindowTests {
    private func makeController(
        defaults: UserDefaults = EditorTestSupport.makeUserDefaults(),
        settings: AppSettings? = nil,
        locate: @escaping GitExecutableStatus.Locate = SettingsWindowTests.foundGit
    ) -> SettingsWindowController {
        let settings = settings ?? AppSettings(userDefaults: defaults)
        return SettingsWindowController(
            settings: settings,
            userDefaults: defaults,
            gitStatus: GitExecutableStatus(settings: settings, locate: locate),
            animatesResize: false
        )
    }

    /// git を実行しない探し方。手動指定があればそれを、なければ `/usr/bin/git` を返す
    nonisolated static let foundGit: GitExecutableStatus.Locate = { override in
        GitExecutableStatus.Located(url: override ?? URL(filePath: "/usr/bin/git"), version: "git version 2.50.1")
    }

    // MARK: - ウィンドウの体裁

    /// 標準の設定ウィンドウの体裁: ツールバーのペイン、大きさは変えられない、復元しない、ウィンドウタブに入れない
    @Test func windowUsesTheStandardSettingsStyle() throws {
        let controller = makeController()
        let window = try #require(controller.window)
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(!window.styleMask.contains(.resizable))
        #expect(!window.styleMask.contains(.miniaturizable))
        #expect(window.toolbarStyle == .preference)
        #expect(!window.isRestorable)
        #expect(window.tabbingMode == .disallowed)
        #expect(!window.isReleasedWhenClosed)
        #expect(window.identifier?.rawValue == SettingsWindowController.windowIdentifier)
        #expect(window.accessibilityIdentifier() == SettingsWindowController.windowIdentifier)
        #expect(window.contentViewController === controller.tabViewController)
        #expect(controller.tabViewController.tabStyle == .toolbar)
        // 普通のウィンドウなので、出ているときはメインになれる（ワークスペースのウィンドウがメインでなくなり、自動保存が走る。
        // 設計書 2.2）。canBecomeMain は出ていないウィンドウでは偽になるので、ここではキーになれることだけを確かめる
        #expect(window.canBecomeKey)
        #expect(!(window is NSPanel))
    }

    /// ペインは「一般」「エディタ」「差分」「Git」「エージェント」の 5 つ（T52、T75）。中身は SwiftUI を NSHostingController で載せる
    @Test func hasGeneralEditorDiffGitAndAgentPanes() throws {
        let controller = makeController()
        let items = controller.tabViewController.tabViewItems
        #expect(items.map { $0.identifier as? String } == ["general", "editor", "diff", "git", "agent"])
        #expect(items.map(\.label) == [
            String(localized: "General"), String(localized: "Editor"), String(localized: "Diff"), String(localized: "Git"),
            String(localized: "Agent"),
        ])
        #expect(items.allSatisfy { $0.image != nil })
        let panes = items.compactMap { $0.viewController as? SettingsPaneHostingController }
        #expect(panes.map(\.pane) == [.general, .editor, .diff, .git, .agent])
        #expect(panes.allSatisfy { $0.sizingOptions.isEmpty })
    }

    /// ウィンドウのタイトルは選んだペインの名前
    @Test func titleFollowsTheSelectedPane() throws {
        let controller = makeController()
        let window = try #require(controller.window)
        #expect(controller.selectedPane == .general)
        #expect(window.title == SettingsPane.general.title)
        controller.selectedPane = .editor
        #expect(window.title == SettingsPane.editor.title)
        controller.selectedPane = .general
        #expect(window.title == SettingsPane.general.title)
    }

    /// ペインを選ぶと、左上を保ったまま、中身の大きさにウィンドウを合わせる
    @Test func selectingAPaneFitsTheWindowKeepingTheTopLeft() throws {
        let controller = makeController()
        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        let panes = controller.tabViewController.tabViewItems.compactMap { $0.viewController as? SettingsPaneHostingController }
        let general = try #require(panes.first { $0.pane == .general }).idealContentSize
        let editor = try #require(panes.first { $0.pane == .editor }).idealContentSize
        #expect(general.width == SettingsPane.contentWidth)
        #expect(editor.width == SettingsPane.contentWidth)
        #expect(general.height > 0)
        #expect(editor.height > general.height)

        #expect(contentView.frame.size == general)
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)

        controller.selectedPane = .editor
        #expect(contentView.frame.size == editor)
        #expect(NSPoint(x: window.frame.minX, y: window.frame.maxY) == topLeft)

        controller.selectedPane = .general
        #expect(contentView.frame.size == general)
        #expect(NSPoint(x: window.frame.minX, y: window.frame.maxY) == topLeft)
    }

    /// 最後に選んだペインで開く（Safari、Xcode と同じ）。保存先は渡した UserDefaults
    @Test func remembersTheLastSelectedPane() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let first = makeController(defaults: defaults)
        first.selectedPane = .editor
        #expect(defaults.string(forKey: SettingsWindowController.DefaultsKey.selectedPane) == "editor")

        let second = makeController(defaults: defaults)
        #expect(second.selectedPane == .editor)
        #expect(second.window?.title == SettingsPane.editor.title)
    }

    @Test func unknownSavedPaneOpensGeneral() {
        let defaults = EditorTestSupport.makeUserDefaults { $0.set("agents", forKey: SettingsWindowController.DefaultsKey.selectedPane) }
        #expect(makeController(defaults: defaults).selectedPane == .general)
    }

    /// 「差分」「Git」「エージェント」のペインも、幅はほかと同じで、高さは中身の理想の高さ（T52、T75）
    @Test func diffGitAndAgentPanesFitTheWindow() throws {
        let controller = makeController()
        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)
        for pane in [SettingsPane.diff, .git, .agent] {
            let hosting = try #require(
                controller.tabViewController.tabViewItems.compactMap { $0.viewController as? SettingsPaneHostingController }
                    .first { $0.pane == pane }
            )
            controller.selectedPane = pane
            #expect(window.title == pane.title)
            #expect(hosting.idealContentSize.width == SettingsPane.contentWidth)
            #expect(hosting.idealContentSize.height > 0)
            #expect(contentView.frame.size == hosting.idealContentSize)
        }
    }

    // MARK: - git の実行ファイル（SET-05。T52）

    /// 選んだ git のパスが設定に入る。存在しないパスは入らない（探す）
    @Test func chosenGitGoesToTheSettings() throws {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        let controller = makeController(defaults: defaults, settings: settings)

        controller.applyChosenGit(URL(filePath: "/bin/sh"))
        #expect(settings.gitExecutablePath == URL(filePath: "/bin/sh"))
        #expect(defaults.string(forKey: AppSettings.Key.gitExecutablePath) == "/bin/sh")

        controller.applyChosenGit(URL(filePath: "/no/such/git"))
        #expect(settings.gitExecutablePath == nil)
        #expect(defaults.object(forKey: AppSettings.Key.gitExecutablePath) == nil)
    }

    // MARK: - claude の実行ファイル（SET-06。T75）

    /// `claude` を選ぶパネルは git と同じ体裁。最初のディレクトリは手動指定か、解決した `claude` のディレクトリ
    @Test func claudePanelStartsAtTheCurrentClaude() {
        let detection = AgentDetection(
            provider: .claudeCode, executable: URL(filePath: "/opt/homebrew/bin/claude"), source: .path,
            version: nil, compatibility: .unknown, login: .unknown
        )
        let located = SettingsWindowController.makeClaudePanel(current: nil, located: .detected(detection))
        #expect(located.canChooseFiles && !located.canChooseDirectories && located.showsHiddenFiles)
        #expect(located.directoryURL?.standardizedFileURL.path(percentEncoded: false).hasSuffix("/opt/homebrew/bin/") == true)
        #expect(located.message == SettingsStrings.chooseClaudePanelMessage)
        let current = SettingsWindowController.makeClaudePanel(current: URL(filePath: "/usr/local/bin/claude"), located: .detected(detection))
        #expect(current.directoryURL?.standardizedFileURL.path(percentEncoded: false).hasSuffix("/usr/local/bin/") == true)
    }

    /// エージェントを使わない起動では、「エージェント」のペインは「使えない」を出し、探さない
    @Test func agentPaneWithoutAnAgentIsUnavailable() {
        let controller = makeController()
        #expect(controller.agentStatus.state == .unavailable)
        controller.agentStatus.refresh()
        #expect(controller.agentStatus.state == .unavailable)
    }

    /// git を選ぶパネルはファイルだけで、隠しファイルも出す。最初のディレクトリは手動指定か、解決した git のディレクトリ
    @Test func gitPanelStartsAtTheCurrentGit() {
        let chosen = SettingsWindowController.makeGitPanel(current: URL(filePath: "/opt/homebrew/bin/git"), located: .locating)
        #expect(chosen.canChooseFiles)
        #expect(!chosen.canChooseDirectories)
        #expect(!chosen.allowsMultipleSelection)
        #expect(chosen.showsHiddenFiles)
        #expect(chosen.directoryURL?.path(percentEncoded: false).hasPrefix("/opt/homebrew/bin") == true)

        let located = SettingsWindowController.makeGitPanel(current: nil, located: .found(path: "/usr/bin/git", version: "git version 2.50.1"))
        #expect(located.directoryURL?.path(percentEncoded: false).hasPrefix("/usr/bin") == true)
    }

    // MARK: - フォント（SET-03）

    /// フォントパネルで選んだフォントが設定に入る。システムの等幅フォントは名前を保存しない
    @Test func chosenFontGoesToTheSettings() throws {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        let controller = makeController(defaults: defaults, settings: settings)

        controller.applyChosenFont(try #require(NSFont(name: "Menlo-Regular", size: 15)))
        #expect(settings.editorFont == EditorFont(name: "Menlo-Regular", size: 15))
        #expect(defaults.string(forKey: AppSettings.Key.editorFontName) == "Menlo-Regular")

        controller.applyChosenFont(NSFont.monospacedSystemFont(ofSize: 12, weight: .bold))
        #expect(settings.editorFont == EditorFont(name: nil, size: 12))
        #expect(defaults.object(forKey: AppSettings.Key.editorFontName) == nil)

        controller.applyChosenFont(try #require(NSFont(name: "Menlo-Regular", size: 500)))
        #expect(settings.editorFont == EditorFont(name: "Menlo-Regular", size: EditorFont.sizeRange.upperBound))
    }

    /// フォントパネルは書体、大きさ、コレクションだけを出す
    @Test func fontPanelShowsOnlyFaceSizeAndCollection() {
        let controller = makeController()
        #expect(controller.validModesForFontPanel(NSFontPanel.shared) == [.face, .size, .collection])
    }

    /// 閉じたら、フォントパネルの宛先を外す（ほかのウィンドウでパネルを使っても設定が変わらない）
    @Test func closingTheWindowReleasesTheFontPanel() throws {
        let controller = makeController()
        let manager = NSFontManager.shared
        let previous = manager.target
        defer { manager.target = previous }
        manager.target = controller

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        #expect(manager.target == nil)

        // ほかの宛先は外さない
        let other = NSObject()
        manager.target = other
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        #expect(manager.target === other)
    }

    @Test func editorFontDisplayText() {
        let system = EditorFont(name: nil, size: 13).displayText
        #expect(system.hasPrefix(SettingsStrings.systemMonospacedFont))
        #expect(system.hasSuffix(" 13"))
        #expect(EditorFont(name: nil, size: 12.5).displayText.hasSuffix("12.5"))
        let menlo = EditorFont(name: "Menlo-Regular", size: 11).displayText
        #expect(menlo.hasPrefix("Menlo"))
        #expect(menlo.hasSuffix("11"))
    }

    // MARK: - メニューとほかの流れ（設計書 2.1、2.3）

    /// アプリケーションメニューの「設定…」（⌘,）は「について」の後に区切りを挟んで置く
    @Test func appMenuHasSettingsAfterAbout() throws {
        let menu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items.first?.submenu)
        let index = try #require(menu.items.firstIndex { $0.action == #selector(AppDelegate.showSettingsWindow(_:)) })
        let item = menu.items[index]
        #expect(item.title == SettingsStrings.menuItem)
        #expect(item.keyEquivalent == ",")
        #expect(item.keyEquivalentModifierMask == .command)
        #expect(item.target == nil)
        #expect(menu.items[index - 1].isSeparatorItem)
        #expect(menu.items[index - 2].action == #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        #expect(menu.items[index + 1].isSeparatorItem)
        #expect(menu.items.filter { $0.action == #selector(AppDelegate.showSettingsWindow(_:)) }.count == 1)
    }

    /// ⌘W は設定ウィンドウを閉じる（項目名は「ウインドウを閉じる」）。⇧⌘W の項目（同じ名前）は隠れる
    @Test func commandWClosesTheSettingsWindow() throws {
        let controller = makeController()
        let window = try #require(controller.window)
        let target = CloseCommandTarget(keyWindow: window)
        guard case .window(let closing) = target else {
            Issue.record("設定ウィンドウが閉じる対象にならない")
            return
        }
        #expect(closing === window)
        let closeTabItem = NSMenuItem(title: "", action: #selector(AppDelegate.closeTabOrWindow(_:)), keyEquivalent: "w")
        let closeWindowItem = NSMenuItem(title: CloseCommandTitles.closeWindow, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        #expect(target.apply(toCloseTabOrWindowItem: closeTabItem, closeWindowItem: closeWindowItem))
        #expect(closeTabItem.title == CloseCommandTitles.closeWindow)
        #expect(closeWindowItem.isHidden)
    }

    /// 設定ウィンドウは 1 つだけで、アプリの設定と UserDefaults を使う。ワークスペースのウィンドウには数えない
    @Test func appDelegateReusesOneSettingsWindow() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        let first = delegate.preparedSettingsWindowController()
        let second = delegate.preparedSettingsWindowController()
        #expect(first === second)
        #expect(delegate.settingsWindowController === first)
        #expect(first.settings === delegate.services.settings)
        #expect(delegate.windowManager.windowControllers.isEmpty)
        #expect(first.window?.isVisible == false)
    }
}

/// 外観の適用（T21。仕様 SET-02、設計書 2.2）。ホストの `NSApp.appearance` は変えない
@MainActor
struct AppearanceControllerTests {
    @Test func appliesTheCurrentValueAndFollowsChanges() async {
        let settings = EditorTestSupport.makeSettings { $0.set("dark", forKey: AppSettings.Key.appearance) }
        var applied: [NSAppearance.Name?] = []
        let controller = AppearanceController(settings: settings) { applied.append($0?.name) }
        controller.start()
        #expect(applied == [.darkAqua])

        settings.appearance = .light
        await yieldUntil { applied.count == 2 }
        #expect(applied == [.darkAqua, .aqua])

        settings.appearance = .system
        await yieldUntil { applied.count == 3 }
        #expect(applied == [.darkAqua, .aqua, nil])
        #expect(controller.appliedAppearance == .system)
    }

    /// 2 回目の `start()` は何もしない
    @Test func startIsIdempotent() {
        let settings = EditorTestSupport.makeSettings()
        var count = 0
        let controller = AppearanceController(settings: settings) { _ in count += 1 }
        controller.start()
        controller.start()
        #expect(count == 1)
    }

    /// ホストのアプリは、テストの UserDefaults の既定（システム）で外観を当てている
    @Test func hostAppliesTheSystemAppearance() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.appearanceController.appliedAppearance == delegate.services.settings.appearance)
    }
}

/// 設定の変更が、開いているすべてのウィンドウのエディタに伝わる（T21。仕様 SET-03、設計書 8.1）。画面には出さない
@MainActor
final class EditorSettingsPropagationTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "EditorSettingsPropagationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func tearDown() {
        fixtures.forEach { $0.tearDown() }
    }

    /// 同じ設定を使う 2 つのウィンドウ（それぞれにタブを 2 つ）
    private func makeWindows(settings: AppSettings) throws -> [EditorTabsFixture] {
        let files = ["a.txt": Data("\talpha\n".utf8), "b.txt": Data("beta\n".utf8)]
        let windows = try (0..<2).map { _ in try EditorTabsFixture(files: files, in: temporaryDirectory, settings: settings) }
        fixtures += windows
        return windows
    }

    private func editors(in fixture: EditorTabsFixture, _ documents: [OpenDocument]) throws -> [CodeTextView] {
        try documents.map { try #require(try fixture.controller(for: $0).editor?.textView) }
    }

    @Test func fontTabWidthAndWrappingReachEveryOpenEditor() async throws {
        defer { tearDown() }
        let settings = EditorTestSupport.makeSettings()
        var editors: [CodeTextView] = []
        for window in try makeWindows(settings: settings) {
            let a = await window.open("a.txt", .pinned)
            let b = await window.open("b.txt", .pinned)
            editors += try self.editors(in: window, [a, b])
        }
        #expect(editors.count == 4)
        #expect(editors.allSatisfy { $0.isWrappingLines && $0.textStyle.tabWidth == 4 })

        settings.editorFont = EditorFont(name: "Menlo-Regular", size: 17)
        settings.tabWidth = 8
        settings.wrapsLines = false
        await yieldUntil {
            editors.allSatisfy { !$0.isWrappingLines && $0.textStyle.tabWidth == 8 && $0.textStyle.font.fontName == "Menlo-Regular" }
        }

        for editor in editors {
            let storage = try #require(editor.textStorage)
            #expect((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName == "Menlo-Regular")
            #expect((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 17)
            let paragraph = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            #expect(paragraph.defaultTabInterval == editor.textStyle.spaceWidth * 8)
            #expect(editor.enclosingScrollView?.hasHorizontalScroller == true)
        }
    }

    /// 表示メニューの「行を折り返す」で切り替えたエディタは、設定の折り返しを変えても自分の状態を保つ。
    /// 切り替えていないエディタは設定に従い、新しく開くエディタは設定の値で始まる（計画 8.3 の G3。設計書 8.1）
    @Test func toggledEditorKeepsItsWrappingAndNewEditorsFollowTheSetting() async throws {
        defer { tearDown() }
        let settings = EditorTestSupport.makeSettings()
        let window = try #require(try makeWindows(settings: settings).first)
        let a = await window.open("a.txt", .pinned)
        let toggled = try #require(try editors(in: window, [a]).first)
        toggled.toggleLineWrapping(nil)
        #expect(!toggled.isWrappingLines)
        #expect(settings.wrapsLines)

        settings.wrapsLines = false
        let b = await window.open("b.txt", .pinned)
        let opened = try #require(try editors(in: window, [b]).first)
        #expect(!opened.isWrappingLines)

        settings.wrapsLines = true
        await yieldUntil { opened.isWrappingLines }
        #expect(!toggled.isWrappingLines)
        #expect(toggled.wrapsLinesOverride == false)
    }

    /// インデントを判定できない文書の Tab キーは、設定のタブ幅のスペースを入れる（計画 8.3 の G4）。設定を変えると次の Tab から変わる
    @Test func tabKeyFollowsTheTabWidthSetting() async throws {
        defer { tearDown() }
        let settings = EditorTestSupport.makeSettings()
        let window = try #require(try makeWindows(settings: settings).first)
        let b = await window.open("b.txt", .pinned)
        let editor = try #require(try editors(in: window, [b]).first)
        #expect(b.textDocument?.indentation == nil)

        settings.tabWidth = 2
        await yieldUntil { editor.textStyle.tabWidth == 2 }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        #expect(editor.string == "  beta\n")
    }
}
