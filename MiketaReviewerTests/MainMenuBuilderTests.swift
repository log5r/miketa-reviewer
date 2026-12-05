import AppKit
@testable import MiketaReviewer
import Testing

/// メインメニューの骨格（設計書 2.1、NFR-08）。
@MainActor
struct MainMenuBuilderTests {
    private let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()

    private func submenu(at index: Int) throws -> NSMenu {
        try #require(mainMenu.menu.items[index].submenu)
    }

    private func item(in menu: NSMenu, action: Selector) -> NSMenuItem? {
        menu.items.first { $0.action == action }
    }

    private func allItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items + menu.items.compactMap(\.submenu).flatMap { allItems(in: $0) }
    }

    @Test func hasStandardMenusInOrder() throws {
        #expect(mainMenu.menu.items.count == 8)
        #expect(mainMenu.menu.items.allSatisfy { $0.submenu != nil })
        #expect(try submenu(at: 0).title == "MiketaReviewer")
        #expect(try submenu(at: 1).title == String(localized: "File"))
        #expect(try submenu(at: 2).title == String(localized: "Edit"))
        #expect(try submenu(at: 3).title == String(localized: "View"))
        #expect(try submenu(at: 4).title == SourceControlStrings.menuTitle)
        #expect(try submenu(at: 5).title == AgentStrings.menuTitle)
        #expect(try submenu(at: 6) === mainMenu.windowsMenu)
        #expect(try submenu(at: 7) === mainMenu.helpMenu)
    }

    /// エージェント > 新しいセッション（⌃⌘N。T64）。受け手はワークスペースのウィンドウ
    @Test func agentMenuStartsANewSession() throws {
        let menu = try submenu(at: 5)
        let newSession = try #require(item(in: menu, action: #selector(WorkspaceWindowController.startNewAgentSession(_:))))
        #expect(newSession.title == AgentStrings.newSession)
        #expect(newSession.keyEquivalent == "n")
        #expect(newSession.keyEquivalentModifierMask == [.command, .control])
        #expect(newSession.target == nil)
    }

    /// エージェント > 停止（⌘.）と 選択範囲をエージェントに追加（⌃⌘A）（T66）。受け手はワークスペースのウィンドウ
    @Test func agentMenuStopsAndAddsTheSelection() throws {
        let menu = try submenu(at: 5)
        let stop = try #require(item(in: menu, action: #selector(WorkspaceWindowController.stopAgentTurn(_:))))
        #expect(stop.title == AgentStrings.stop)
        #expect(stop.keyEquivalent == ".")
        #expect(stop.keyEquivalentModifierMask == [.command])
        #expect(stop.target == nil)
        let add = try #require(item(in: menu, action: #selector(WorkspaceWindowController.addSelectionToAgent(_:))))
        #expect(add.title == AgentStrings.addSelectionToAgent)
        #expect(add.keyEquivalent == "a")
        #expect(add.keyEquivalentModifierMask == [.command, .control])
        #expect(add.target == nil)
    }

    /// エージェント > 今回だけ許可（⌃⌘Y）、常に許可（⌃⌥⌘Y）、拒否…（⌃⌘⌫）（T67）。停止の後に区切りでまとめる
    @Test func agentMenuAnswersPermissionRequests() throws {
        let menu = try submenu(at: 5)
        let expected: [(Selector, String, String, NSEvent.ModifierFlags)] = [
            (#selector(WorkspaceWindowController.allowAgentPermissionOnce(_:)), AgentStrings.allowOnce, "y", [.command, .control]),
            (#selector(WorkspaceWindowController.allowAgentPermissionAlways(_:)), AgentStrings.allowAlways, "y", [.command, .control, .option]),
            (#selector(WorkspaceWindowController.denyAgentPermission(_:)), AgentStrings.deny, "\u{8}", [.command, .control]),
        ]
        for (action, title, key, modifiers) in expected {
            let item = try #require(item(in: menu, action: action))
            #expect(item.title == title)
            #expect(item.keyEquivalent == key)
            #expect(item.keyEquivalentModifierMask == modifiers)
            #expect(item.target == nil)
        }
        let groups = menu.items.split(whereSeparator: \.isSeparatorItem).map { $0.compactMap(\.action) }
        #expect(groups[1] == expected.map(\.0))
    }

    /// 「エージェント」のメニュー（T77。NFR-08）は、エージェントのコマンドをこの並びですべて持ち、どの項目にもキーがある。
    /// 編集の提案への応答（承認、拒否、編集して承認）は提案のタブのボタンと権限要求の項目（⌃⌘Y、⌃⌘⌫）で行うので、項目を足さない
    @Test func agentMenuCoversEveryAgentCommand() throws {
        let menu = try submenu(at: 5)
        #expect(menu.items.compactMap(\.action) == [
            #selector(WorkspaceWindowController.startNewAgentSession(_:)),
            #selector(WorkspaceWindowController.resumeAgentSession(_:)),
            #selector(WorkspaceWindowController.stopAgentTurn(_:)),
            #selector(WorkspaceWindowController.allowAgentPermissionOnce(_:)),
            #selector(WorkspaceWindowController.allowAgentPermissionAlways(_:)),
            #selector(WorkspaceWindowController.denyAgentPermission(_:)),
            #selector(WorkspaceWindowController.addSelectionToAgent(_:)),
            #selector(WorkspaceWindowController.addReviewComment(_:)),
        ])
        let commands = menu.items.filter { !$0.isSeparatorItem }
        #expect(commands.allSatisfy { !$0.keyEquivalent.isEmpty && !$0.title.isEmpty })
        #expect(Set(commands.map(\.title)).count == commands.count)
    }

    /// ソース管理 > コミット…（T47。計画 2 の G21）。入力欄へ移るだけなので、キー等価を付けない（コミットは入力欄の ⌘↩）
    @Test func sourceControlMenuStartsWithCommit() throws {
        let menu = try submenu(at: 4)
        let commit = menu.items[0]
        #expect(commit.title == SourceControlStrings.commit)
        #expect(commit.action == #selector(WorkspaceWindowController.showCommitMessage(_:)))
        #expect(commit.keyEquivalent.isEmpty)
        #expect(commit.target == nil)
        #expect(menu.items[1].isSeparatorItem)
        #expect(menu.items[2].action == #selector(ChangesNavigatorViewController.stageSelectedChanges(_:)))
    }

    @Test func servicesMenuIsInTheAppMenu() throws {
        let appMenu = try submenu(at: 0)
        #expect(appMenu.items.contains { $0.submenu === mainMenu.servicesMenu })
        #expect(mainMenu.servicesMenu.items.isEmpty)
    }

    @Test func appMenuHasStandardCommands() throws {
        let appMenu = try submenu(at: 0)
        let about = try #require(item(in: appMenu, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        #expect(about.title == String(localized: "About \("MiketaReviewer")"))
        let quit = try #require(item(in: appMenu, action: #selector(NSApplication.terminate(_:))))
        #expect(quit.keyEquivalent == "q")
        #expect(quit.keyEquivalentModifierMask == .command)
        let hideOthers = try #require(item(in: appMenu, action: #selector(NSApplication.hideOtherApplications(_:))))
        #expect(hideOthers.keyEquivalent == "h")
        #expect(hideOthers.keyEquivalentModifierMask == [.command, .option])
    }

    @Test func fileMenuOpensFolderWithCommandO() throws {
        let open = try #require(item(in: try submenu(at: 1), action: #selector(AppDelegate.openFolder(_:))))
        #expect(open.keyEquivalent == "o")
        #expect(open.keyEquivalentModifierMask == .command)
        #expect(open.target == nil)
    }

    /// 制限モードから信頼済みに切り替える項目（WS-07）。受け手はワークスペースのウィンドウ
    @Test func fileMenuHasTrustFolderCommand() throws {
        let trust = try #require(item(in: try submenu(at: 1), action: #selector(WorkspaceWindowController.trustWorkspace(_:))))
        #expect(trust.title == String(localized: "Trust Folder…"))
        #expect(trust.target == nil)
    }

    /// 閉じると保存（T12。仕様 ED-01、設計書 2.3）。クイックルックの後に Xcode と同じ順に並べる
    @Test func fileMenuHasCloseAndSaveCommands() throws {
        let fileMenu = try submenu(at: 1)
        let closeWindow = try #require(item(in: fileMenu, action: #selector(NSWindow.performClose(_:))))
        #expect(closeWindow.title == CloseCommandTitles.closeWindow)
        #expect(closeWindow.keyEquivalent == "w")
        #expect(closeWindow.keyEquivalentModifierMask == [.command, .shift])
        // ⌘W の項目が「ウインドウを閉じる」の間は隠すが、⇧⌘W は効いたままにする
        #expect(closeWindow.allowsKeyEquivalentWhenHidden)
        let closeTab = try #require(item(in: fileMenu, action: #selector(AppDelegate.closeTabOrWindow(_:))))
        #expect(closeTab.title == CloseCommandTitles.closeTab)
        #expect(closeTab.keyEquivalent == "w")
        #expect(closeTab.keyEquivalentModifierMask == .command)
        let save = try #require(item(in: fileMenu, action: #selector(WorkspaceWindowController.saveDocument(_:))))
        #expect(save.title == String(localized: "Save"))
        #expect(save.keyEquivalent == "s")
        #expect(save.keyEquivalentModifierMask == .command)
        #expect(save.target == nil)
        let saveAll = try #require(item(in: fileMenu, action: #selector(WorkspaceWindowController.saveAllEditorDocuments(_:))))
        #expect(saveAll.title == String(localized: "Save All"))
        #expect(saveAll.keyEquivalent == "s")
        #expect(saveAll.keyEquivalentModifierMask == [.command, .option])
        #expect(saveAll.isAlternate)

        let quickLook = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.toggleQuickLook(_:))))
        let order = [quickLook, closeWindow, closeTab, save, saveAll].map { fileMenu.index(of: $0) }
        #expect(order == order.sorted())
        // 代替の項目は、元の項目のすぐ後に置く
        #expect(fileMenu.index(of: save) + 1 == fileMenu.index(of: saveAll))
        // NSDocumentController が受けて有効にしてしまう標準のセレクタは使わない
        #expect(!allItems(in: mainMenu.menu).contains { $0.action == #selector(NSDocumentController.saveAllDocuments(_:)) })
    }

    /// ファイルツリーのコマンド（FT-05、FT-06）。受け手はレスポンダチェーンのファイルツリー
    @Test func fileMenuHasShowInFinderAndQuickLook() throws {
        let fileMenu = try submenu(at: 1)
        let reveal = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.showInFinder(_:))))
        #expect(reveal.title == FileCommandTitles.showInFinder)
        #expect(reveal.keyEquivalent == "r")
        #expect(reveal.keyEquivalentModifierMask == [.command, .option])
        let quickLook = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.toggleQuickLook(_:))))
        #expect(quickLook.keyEquivalent == "y")
        #expect(quickLook.keyEquivalentModifierMask == .command)
    }

    /// タブで開く（T11）。ツリーの ⌘↓ と同じセレクタで、Finder に表示の前に置く。キー等価は付けない（設計書 2.1）
    @Test func fileMenuHasOpenInTab() throws {
        let fileMenu = try submenu(at: 1)
        let openInTab = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.openInTab(_:))))
        #expect(openInTab.title == FileCommandTitles.openInTab)
        #expect(openInTab.keyEquivalent.isEmpty)
        let index = fileMenu.index(of: openInTab)
        let reveal = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.showInFinder(_:))))
        #expect(index + 1 == fileMenu.index(of: reveal))
    }

    /// ファイル操作（T14）。新規ファイル・新規フォルダは「開く…」の前、名前の変更・複製・ゴミ箱はクイックルックの後。
    /// Return と ⌘⌫ はテキスト編集のキーなので、名前を変更とゴミ箱に入れるにはキー等価を付けない（設計書 2.1）
    @Test func fileMenuHasFileOperationCommands() throws {
        let fileMenu = try submenu(at: 1)
        let newFile = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.createFile(_:))))
        let newFolder = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.createFolder(_:))))
        let open = try #require(item(in: fileMenu, action: #selector(AppDelegate.openFolder(_:))))
        #expect(newFile.title == FileCommandTitles.newFile)
        #expect(newFile.keyEquivalent == "n")
        #expect(newFile.keyEquivalentModifierMask == .command)
        #expect(newFolder.title == FileCommandTitles.newFolder)
        #expect(newFolder.keyEquivalent == "n")
        #expect(newFolder.keyEquivalentModifierMask == [.command, .shift])
        #expect(fileMenu.index(of: newFile) == 0)
        #expect(fileMenu.index(of: newFolder) == 1)
        #expect(fileMenu.index(of: newFolder) < fileMenu.index(of: open))

        let quickLook = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.toggleQuickLook(_:))))
        let rename = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.renameFileItem(_:))))
        let duplicate = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.duplicateFileItems(_:))))
        let trash = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.moveFileItemsToTrash(_:))))
        let closeWindow = try #require(item(in: fileMenu, action: #selector(NSWindow.performClose(_:))))
        #expect(rename.title == FileCommandTitles.rename)
        #expect(rename.keyEquivalent.isEmpty)
        #expect(duplicate.title == FileCommandTitles.duplicate)
        #expect(duplicate.keyEquivalent == "d")
        #expect(duplicate.keyEquivalentModifierMask == .command)
        #expect(trash.title == FileCommandTitles.moveToTrash)
        #expect(trash.keyEquivalent.isEmpty)
        #expect(fileMenu.item(at: fileMenu.index(of: quickLook) + 1)?.isSeparatorItem == true)
        let order = [quickLook, rename, duplicate, trash, closeWindow].map { fileMenu.index(of: $0) }
        #expect(order == order.sorted())
        #expect(fileMenu.index(of: rename) + 2 == fileMenu.index(of: trash))
    }

    /// タブを移るコマンド（T11）。ウインドウメニューに、AppKit のウインドウタブの項目とは別に置く
    @Test func windowMenuHasEditorTabCommands() throws {
        let windowMenu = mainMenu.windowsMenu
        let previous = try #require(item(in: windowMenu, action: #selector(WorkspaceWindowController.selectPreviousEditorTab(_:))))
        let next = try #require(item(in: windowMenu, action: #selector(WorkspaceWindowController.selectNextEditorTab(_:))))
        #expect(previous.title == String(localized: "Select Previous Tab"))
        #expect(previous.keyEquivalent == "{")
        #expect(previous.keyEquivalentModifierMask == .command)
        #expect(next.title == String(localized: "Select Next Tab"))
        #expect(next.keyEquivalent == "}")
        #expect(next.keyEquivalentModifierMask == .command)
        #expect(windowMenu.index(of: previous) + 1 == windowMenu.index(of: next))
    }

    @Test func editMenuHasCopyPathCommands() throws {
        let editMenu = try submenu(at: 2)
        let copyPath = try #require(item(in: editMenu, action: #selector(FileNavigatorViewController.copyPath(_:))))
        #expect(copyPath.title == FileCommandTitles.copyPath)
        #expect(copyPath.keyEquivalent == "c")
        #expect(copyPath.keyEquivalentModifierMask == [.command, .option])
        let copyRelative = try #require(item(in: editMenu, action: #selector(FileNavigatorViewController.copyRelativePath(_:))))
        #expect(copyRelative.keyEquivalent == "c")
        #expect(copyRelative.keyEquivalentModifierMask == [.command, .option, .shift])
    }

    @Test func editMenuHasStandardTextCommands() throws {
        let editMenu = try submenu(at: 2)
        let actions = editMenu.items.compactMap(\.action)
        for selector in [Selector(("undo:")), Selector(("redo:")), #selector(NSText.cut(_:)), #selector(NSText.copy(_:)),
                         #selector(NSText.paste(_:)), #selector(NSText.selectAll(_:))] {
            #expect(actions.contains(selector), "missing \(selector)")
        }
        let redo = try #require(item(in: editMenu, action: Selector(("redo:"))))
        #expect(redo.keyEquivalent == "z")
        #expect(redo.keyEquivalentModifierMask == [.command, .shift])
    }

    /// AppKit が自動で足す項目と重ならないよう、全画面表示はひとつだけ置き、タブの項目は置かない。
    @Test func doesNotDuplicateItemsAppKitAdds() throws {
        let items = allItems(in: mainMenu.menu)
        #expect(items.filter { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }.count == 1)
        for selector in [#selector(NSWindow.toggleTabBar(_:)), #selector(NSWindow.toggleTabOverview(_:)),
                         #selector(NSWindow.mergeAllWindows(_:)), #selector(NSWindow.selectNextTab(_:))] {
            #expect(!items.contains { $0.action == selector }, "unexpected \(selector)")
        }
        // ヘルプの検索欄は AppKit が足すので置かない（置くのは謝辞だけ）
        #expect(mainMenu.helpMenu.items.map(\.action) == [#selector(AppDelegate.showAcknowledgments(_:))])
    }

    /// メインメニューのキー等価は、テキスト編集の標準のキーバインドと重ならない（設計書 2.1）。
    /// 重なると、メニューがキーをビューより先に受けて、すべてのテキスト入力でその編集のキーが効かなくなる
    @Test func noKeyEquivalentShadowsTextEditingKeys() {
        let shadowing = allItems(in: mainMenu.menu).filter(TextEditingKeys.isShadowed(by:))
        #expect(shadowing.isEmpty, "\(shadowing.map { "\($0.title): \($0.keyEquivalentModifierMask.rawValue)-\($0.keyEquivalent)" })")
    }

    /// 判定を確かめる見本（キー、修飾キー、重なるか）
    private struct KeySample: Sendable, CustomTestStringConvertible {
        let key: String
        let modifiers: NSEvent.ModifierFlags
        let shadows: Bool

        init(_ key: String, _ modifiers: NSEvent.ModifierFlags, _ shadows: Bool) {
            self.key = key
            self.modifiers = modifiers
            self.shadows = shadows
        }

        init(function key: Int, _ modifiers: NSEvent.ModifierFlags, _ shadows: Bool) {
            self.init(String(UnicodeScalar(UInt16(key))!), modifiers, shadows)
        }

        var testDescription: String { "\(modifiers.rawValue)-\(key.unicodeScalars.map { String($0.value, radix: 16) })" }
    }

    private nonisolated static let keySamples: [KeySample] = [
        KeySample(function: NSDownArrowFunctionKey, .command, true),
        KeySample(function: NSLeftArrowFunctionKey, [.option, .shift], true),
        KeySample(function: NSUpArrowFunctionKey, [.command, .shift], true),
        KeySample(function: NSEndFunctionKey, [], true),
        KeySample(function: NSDeleteFunctionKey, .control, true),
        KeySample("\u{8}", .command, true),
        KeySample("\u{7F}", .option, true),
        KeySample("e", .control, true),
        KeySample("K", .control, true),
        KeySample(function: NSLeftArrowFunctionKey, [.command, .control], false),
        KeySample("{", .command, false),
        KeySample("e", [.command, .control], false),
        KeySample("w", .command, false),
    ]

    /// 上の判定が、重なるキーを見つけ、重ならないキーを通す
    @Test(arguments: keySamples)
    private func textEditingKeyDetection(sample: KeySample) {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: sample.key)
        item.keyEquivalentModifierMask = sample.modifiers
        #expect(TextEditingKeys.isShadowed(by: item) == sample.shadows)
    }

    /// 全項目（隠した ⇧⌘W の「ウインドウを閉じる」と、⌥ で出る代替の「すべてを保存」を含む）のキー等価が重ならない（T24）。
    /// Shift を含む文字（大文字、`{` など）は、Shift と元のキーに直して比べる（⌘{ と ⇧⌘[ は同じキー）
    @Test func everyKeyEquivalentIsUnique() {
        let items = allItems(in: mainMenu.menu).filter { !$0.keyEquivalent.isEmpty }
        // 隠した項目と代替の項目も比べる対象に入っている
        #expect(items.contains { $0.action == #selector(NSWindow.performClose(_:)) && $0.allowsKeyEquivalentWhenHidden })
        #expect(items.contains { $0.isAlternate })
        let shortcuts = Dictionary(grouping: items, by: KeyShortcut.init(item:))
        let duplicates = shortcuts.filter { $0.value.count > 1 }.map { "\($0.key): \($0.value.map(\.title))" }
        #expect(duplicates.isEmpty, "\(duplicates)")
        // ⌘W と ⇧⌘W は別のキー
        let closeTab = KeyShortcut(key: "w", modifiers: .command)
        let closeWindow = KeyShortcut(key: "w", modifiers: [.command, .shift])
        #expect(shortcuts[closeTab]?.map(\.action) == [#selector(AppDelegate.closeTabOrWindow(_:))])
        #expect(shortcuts[closeWindow]?.map(\.action) == [#selector(NSWindow.performClose(_:))])
    }

    /// 比べ方の見本: Shift を含む文字と、Shift と元のキーの組は同じキー
    @Test func keyShortcutNormalizesShiftedCharacters() {
        func item(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        #expect(KeyShortcut(item: item("{", .command)) == KeyShortcut(item: item("[", [.command, .shift])))
        #expect(KeyShortcut(item: item("W", .command)) == KeyShortcut(item: item("w", [.command, .shift])))
        #expect(KeyShortcut(item: item("!", .command)) == KeyShortcut(item: item("1", [.command, .shift])))
        #expect(KeyShortcut(item: item("w", .command)) != KeyShortcut(item: item("w", [.command, .shift])))
        #expect(KeyShortcut(item: item("s", .command)) != KeyShortcut(item: item("s", [.command, .option])))
    }

    /// 編集 > スピーチ（T24）。TextEdit と同じ置き場で、受け手は NSTextView の標準のアクション
    @Test func editMenuHasSpeechSubmenuAfterFind() throws {
        let editMenu = try submenu(at: 2)
        let titles = editMenu.items.map(\.title)
        let find = try #require(titles.firstIndex(of: String(localized: "Find")))
        let speech = try #require(titles.firstIndex(of: String(localized: "Speech")))
        #expect(speech == find + 1)
        let items = try #require(editMenu.items[speech].submenu).items
        #expect(items.map(\.action) == [#selector(NSTextView.startSpeaking(_:)), #selector(NSTextView.stopSpeaking(_:))])
        #expect(items.allSatisfy { $0.keyEquivalent.isEmpty && $0.target == nil })
        // スペルと文法、自動置換はエディタで切っているので置かない（設計書 2.1）
        let actions = allItems(in: editMenu).compactMap(\.action)
        #expect(!actions.contains(#selector(NSTextView.showGuessPanel(_:))))
        #expect(!actions.contains(#selector(NSTextView.orderFrontSubstitutionsPanel(_:))))
    }

    @Test func everyCommandIsSentThroughTheResponderChain() {
        // サブメニューを持つ項目には、AppKit がサブメニューを開く action と target を設定する
        let commands = allItems(in: mainMenu.menu).filter { $0.action != nil && $0.submenu == nil }
        #expect(!commands.isEmpty)
        #expect(commands.allSatisfy { $0.target == nil })
    }

    /// 起動時（`applicationWillFinishLaunching`）に組み立てたメニューが、ホストのアプリに設定されている。
    /// 設定し直すと AppKit がサービスメニューを差し替えないので、ここでは設定し直さずに確かめる。
    @Test func menuIsInstalledAtLaunch() throws {
        let app = NSApplication.shared
        let mainMenu = try #require(app.mainMenu)
        let installedMenus = allItems(in: mainMenu).compactMap(\.submenu)
        #expect(mainMenu.items.first?.submenu?.items.contains {
            $0.action == #selector(NSApplication.terminate(_:))
        } == true)
        for special in [app.servicesMenu, app.windowsMenu, app.helpMenu] {
            let menu = try #require(special)
            #expect(installedMenus.contains { $0 === menu })
        }
        #expect(allItems(in: mainMenu).contains { $0.action == #selector(AppDelegate.openFolder(_:)) })
    }
}

/// テキスト編集の標準のキーバインド（`NSStandardKeyBindingResponding`、システムの既定のキーバインド）のうち、
/// メインメニューのキー等価にすると、テキスト入力で効かなくなるもの（設計書 2.1）。
///
/// - 矢印、Home、End、Page Up、Page Down: 修飾なし、または ⌘・⌥・⌃ のどれか 1 つ（それぞれ ⇧ 付きを含む）
/// - ⌫（Delete）と ⌦（Forward Delete）: 同じ
/// - Emacs 風の ⌃ と文字（⌃A、⌃E、⌃K など）: ⌃ だけ（⇧ 付きを含む）
@MainActor
enum TextEditingKeys {
    private static let navigationKeys: Set<String> = Set([
        NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSLeftArrowFunctionKey, NSRightArrowFunctionKey,
        NSHomeFunctionKey, NSEndFunctionKey, NSPageUpFunctionKey, NSPageDownFunctionKey, NSDeleteFunctionKey,
    ].map { String(UnicodeScalar(UInt16($0))!) } + ["\u{8}", "\u{7F}"])

    /// Emacs 風のキーバインドの文字（macOS の既定）
    private static let emacsLetters = Set("abdefhklnoptvy".map(String.init))

    static func isShadowed(by item: NSMenuItem) -> Bool {
        guard !item.keyEquivalent.isEmpty else { return false }
        var modifiers = item.keyEquivalentModifierMask.intersection([.command, .option, .control, .shift])
        // 大文字のキー等価は ⇧ を含む
        if item.keyEquivalent != item.keyEquivalent.lowercased() {
            modifiers.insert(.shift)
        }
        let key = item.keyEquivalent.lowercased()
        let primary = modifiers.subtracting(.shift)
        if navigationKeys.contains(key) {
            return [[], .command, .option, .control].contains(primary)
        }
        if emacsLetters.contains(key) {
            return primary == .control
        }
        return false
    }
}

/// メニューのキー等価を、押すキーで比べるための値（T24）。
///
/// AppKit はキー等価の文字に Shift を含めてよい（`W` は ⇧⌘W、`{` は US 配列の ⇧⌘[）。比べるときは、Shift を含む文字を
/// Shift と元のキーに直す。修飾キーは ⌘・⌥・⌃・⇧ だけを見る
struct KeyShortcut: Hashable, CustomStringConvertible {
    /// US 配列で Shift を押して入る記号と、元のキー
    private static let shiftedSymbols: [Character: Character] = [
        "{": "[", "}": "]", "<": ",", ">": ".", "?": "/", ":": ";", "\"": "'", "|": "\\", "+": "=", "_": "-", "~": "`",
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
    ]

    let key: String
    let modifiers: UInt

    init(key: String, modifiers: NSEvent.ModifierFlags) {
        var modifiers = modifiers.intersection([.command, .option, .control, .shift])
        var key = key
        if key.count == 1, let character = key.first {
            if let base = Self.shiftedSymbols[character] {
                key = String(base)
                modifiers.insert(.shift)
            } else if character.isUppercase {
                key = key.lowercased()
                modifiers.insert(.shift)
            }
        }
        self.key = key
        self.modifiers = modifiers.rawValue
    }

    @MainActor
    init(item: NSMenuItem) {
        self.init(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask)
    }

    var description: String {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.filter { flags.contains($0.0) }.map(\.1).joined() + key.uppercased()
    }
}
