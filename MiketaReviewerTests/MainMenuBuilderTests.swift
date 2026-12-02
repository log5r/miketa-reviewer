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
        #expect(mainMenu.menu.items.count == 6)
        #expect(mainMenu.menu.items.allSatisfy { $0.submenu != nil })
        #expect(try submenu(at: 0).title == "MiketaReviewer")
        #expect(try submenu(at: 1).title == String(localized: "File"))
        #expect(try submenu(at: 2).title == String(localized: "Edit"))
        #expect(try submenu(at: 3).title == String(localized: "View"))
        #expect(try submenu(at: 4) === mainMenu.windowsMenu)
        #expect(try submenu(at: 5) === mainMenu.helpMenu)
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

    @Test func fileMenuClosesWindowWithCommandW() throws {
        let close = try #require(item(in: try submenu(at: 1), action: #selector(NSWindow.performClose(_:))))
        #expect(close.keyEquivalent == "w")
        #expect(close.keyEquivalentModifierMask == .command)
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

    /// タブで開く（T11）。ツリーの ⌘↓ と同じセレクタで、Finder に表示の前に置く
    @Test func fileMenuHasOpenInTab() throws {
        let fileMenu = try submenu(at: 1)
        let openInTab = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.openInTab(_:))))
        #expect(openInTab.title == FileCommandTitles.openInTab)
        #expect(openInTab.keyEquivalent == MainMenuBuilder.downArrowKeyEquivalent)
        #expect(openInTab.keyEquivalentModifierMask == .command)
        let index = fileMenu.index(of: openInTab)
        let reveal = try #require(item(in: fileMenu, action: #selector(FileNavigatorViewController.showInFinder(_:))))
        #expect(index + 1 == fileMenu.index(of: reveal))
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

    @Test func everyKeyEquivalentIsUnique() {
        let shortcuts = allItems(in: mainMenu.menu)
            .filter { !$0.keyEquivalent.isEmpty }
            .map { "\($0.keyEquivalentModifierMask.rawValue)-\($0.keyEquivalent)" }
        #expect(Set(shortcuts).count == shortcuts.count)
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
