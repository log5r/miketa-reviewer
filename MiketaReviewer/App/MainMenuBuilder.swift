import AppKit
import DiffCore

/// メインメニューをコードで組み立てる（設計書 2.1、NFR-08）。
///
/// 項目は target を nil にしてレスポンダチェーンへ送り、有効・無効は受け手の `validateMenuItem(_:)` で決める。
/// 次の項目は AppKit が自動で足すので、ここでは足さない（重複させない）。
/// - 「編集」の自動入力、音声入力、絵文字と記号、作文ツール
/// - 「表示」のタブバーの項目（「フルスクリーンにする」は明示的に置き、AppKit に足させない）
/// - 「ウインドウ」のウインドウの一覧、タブとタイル表示の項目
/// - 「ヘルプ」の検索欄
///
/// 項目はタスクごとに足す。まだ働かない項目（ヘルプ、フォルダ全体の検索など）は置かない。
/// キー等価に、テキスト編集の標準のキーバインド（⌘・⌥ と矢印、⌘⌫ など）と重なるものを使わない（設計書 2.1）。
struct MainMenuBuilder {
    /// 組み立てたメニューと、`NSApplication` に知らせる特別なメニュー。
    struct MainMenu {
        let menu: NSMenu
        let servicesMenu: NSMenu
        let windowsMenu: NSMenu
        let helpMenu: NSMenu
        /// ファイル > 最近使った項目を開く のサブメニュー。中身は `RecentFoldersMenuController` が開くたびに作る（設計書 2.2）
        let openRecentMenu: NSMenu
    }

    /// メニューに出すアプリの名前
    var appName: String

    init(appName: String = MainMenuBuilder.defaultAppName) {
        self.appName = appName
    }

    /// バンドルの表示名。なければプロセス名
    static var defaultAppName: String {
        let info = Bundle.main.localizedInfoDictionary ?? Bundle.main.infoDictionary ?? [:]
        return (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? ProcessInfo.processInfo.processName
    }

    /// メニューを組み立てて `app` に設定する。
    @discardableResult
    func install(in app: NSApplication) -> MainMenu {
        let mainMenu = build()
        app.mainMenu = mainMenu.menu
        app.servicesMenu = mainMenu.servicesMenu
        app.windowsMenu = mainMenu.windowsMenu
        app.helpMenu = mainMenu.helpMenu
        return mainMenu
    }

    /// メニューを組み立てる。`NSApplication` には設定しない。
    func build() -> MainMenu {
        let servicesMenu = NSMenu(title: String(localized: "Services", comment: "Menu title"))
        let openRecentMenu = makeOpenRecentMenu()
        let windowsMenu = makeWindowMenu()
        let helpMenu = makeHelpMenu()

        let menu = NSMenu(title: "")
        menu.addSubmenuItem(makeAppMenu(servicesMenu: servicesMenu))
        menu.addSubmenuItem(makeFileMenu(openRecentMenu: openRecentMenu))
        menu.addSubmenuItem(makeEditMenu())
        menu.addSubmenuItem(makeViewMenu())
        menu.addSubmenuItem(makeSourceControlMenu())
        menu.addSubmenuItem(makeAgentMenu())
        menu.addSubmenuItem(windowsMenu)
        menu.addSubmenuItem(helpMenu)
        return MainMenu(
            menu: menu, servicesMenu: servicesMenu, windowsMenu: windowsMenu, helpMenu: helpMenu,
            openRecentMenu: openRecentMenu
        )
    }

    // MARK: - 各メニュー

    private func makeAppMenu(servicesMenu: NSMenu) -> NSMenu {
        // アプリのメニューのタイトルは、メニューバーではアプリ名に置き換わる
        let menu = NSMenu(title: appName)
        menu.addItem(
            title: String(localized: "About \(appName)", comment: "App menu item. The argument is the app name"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:))
        )
        menu.addItem(.separator())
        // 受け手は AppDelegate（T21。設計書 2.3）。標準の位置とキー
        menu.addItem(
            title: SettingsStrings.menuItem,
            action: #selector(AppDelegate.showSettingsWindow(_:)), key: ","
        )
        menu.addItem(.separator())
        let services = NSMenuItem(title: servicesMenu.title, action: nil, keyEquivalent: "")
        services.submenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(
            title: String(localized: "Hide \(appName)", comment: "App menu item. The argument is the app name"),
            action: #selector(NSApplication.hide(_:)), key: "h"
        )
        menu.addItem(
            title: String(localized: "Hide Others", comment: "App menu item"),
            action: #selector(NSApplication.hideOtherApplications(_:)), key: "h", modifiers: [.command, .option]
        )
        menu.addItem(
            title: String(localized: "Show All", comment: "App menu item"),
            action: #selector(NSApplication.unhideAllApplications(_:))
        )
        menu.addItem(.separator())
        menu.addItem(
            title: String(localized: "Quit \(appName)", comment: "App menu item. The argument is the app name"),
            action: #selector(NSApplication.terminate(_:)), key: "q"
        )
        return menu
    }

    private func makeFileMenu(openRecentMenu: NSMenu) -> NSMenu {
        let menu = NSMenu(title: String(localized: "File", comment: "Menu title"))
        // 受け手はファイルツリー（T14）。フォーカスがツリーの外なら、ワークスペースのウィンドウが受けてツリーへ渡す（G49）。
        // Finder と Xcode と同じく「開く…」の前に置く。⇧⌘N は Finder の「新規フォルダ」
        menu.addItem(
            title: FileCommandTitles.newFile,
            action: #selector(FileNavigatorViewController.createFile(_:)), key: "n"
        )
        menu.addItem(
            title: FileCommandTitles.newFolder,
            action: #selector(FileNavigatorViewController.createFolder(_:)), key: "n", modifiers: [.command, .shift]
        )
        menu.addItem(.separator())
        menu.addItem(
            title: String(localized: "Open…", comment: "File menu item that opens a folder"),
            action: #selector(AppDelegate.openFolder(_:)), key: "o"
        )
        menu.addSubmenuItem(openRecentMenu)
        // 受け手はワークスペースのウィンドウ（T20）。Xcode の「Open Quickly…」と同じ置き場とキー。⌘P は印刷（仕様 3.1）
        menu.addItem(
            title: QuickOpenStrings.menuTitle,
            action: #selector(WorkspaceWindowController.showQuickOpen(_:)), key: "o", modifiers: [.command, .shift]
        )
        menu.addItem(.separator())
        // 受け手はワークスペースのウィンドウ。制限モード（未確認を含む）のときだけ有効（WS-07、設計書 2.2）。
        // 使う機会が少ないので、ショートカットは付けない
        menu.addItem(
            title: String(localized: "Trust Folder…", comment: "File menu item that switches the folder from Restricted Mode to trusted"),
            action: #selector(WorkspaceWindowController.trustWorkspace(_:))
        )
        // 受け手はワークスペースのウィンドウ。信頼済みのときだけ有効（T34。設計書 2.2）。「フォルダを信頼…」とは片方だけが有効
        menu.addItem(
            title: String(localized: "Revoke Folder Trust…", comment: "File menu item that revokes trust in the folder and returns to Restricted Mode"),
            action: #selector(WorkspaceWindowController.revokeWorkspaceTrust(_:))
        )
        menu.addItem(.separator())
        // 受け手はファイルツリー（T08）。選択にファイルがなければ無効。キー等価は付けない。⌘↓ はテキスト編集の
        // 「文末へ移動」なので、ツリーが最初の応答者のときのキー入力として受ける（Finder と同じ。設計書 2.1、2.5）
        menu.addItem(
            title: FileCommandTitles.openInTab,
            action: #selector(FileNavigatorViewController.openInTab(_:))
        )
        // 受け手はファイルツリー（T08）。選択がなければ無効。⌥⌘R は「Finder に表示」の慣習（VS Code の Reveal in Finder）。
        // ⌘R は Finder の「囲んでいるフォルダで表示」と Xcode の実行に当たるので使わない
        menu.addItem(
            title: FileCommandTitles.showInFinder,
            action: #selector(FileNavigatorViewController.showInFinder(_:)), key: "r", modifiers: [.command, .option]
        )
        // Finder と同じ ⌘Y。ツリーでは Space でも開閉する（FT-06）
        menu.addItem(
            title: FileCommandTitles.quickLook,
            action: #selector(FileNavigatorViewController.toggleQuickLook(_:)), key: "y"
        )
        menu.addItem(.separator())
        // 受け手はファイルツリー（T14）。Return（名前を変更）と ⌘⌫（ゴミ箱に入れる）はテキスト編集のキーなので、
        // キー等価にせず、ツリーが最初の応答者のときのキー入力として受ける（Finder と同じキー。設計書 2.1、2.5）。
        // ⌘D は Finder の「複製」
        menu.addItem(
            title: FileCommandTitles.rename,
            action: #selector(FileNavigatorViewController.renameFileItem(_:))
        )
        menu.addItem(
            title: FileCommandTitles.duplicate,
            action: #selector(FileNavigatorViewController.duplicateFileItems(_:)), key: "d"
        )
        menu.addItem(
            title: FileCommandTitles.moveToTrash,
            action: #selector(FileNavigatorViewController.moveFileItemsToTrash(_:))
        )
        menu.addItem(.separator())
        // 閉じると保存（T12。仕様 ED-01、設計書 2.3）。Xcode と同じ順に並べる。
        // ⇧⌘W はキーウィンドウを閉じる。ワークスペースのウィンドウは windowShouldClose で未保存を確かめる。
        // ⌘W の項目が「ウインドウを閉じる」と読める間は隠し（AppDelegate の検証）、キーは効いたままにする
        let closeWindow = NSMenuItem(
            title: CloseCommandTitles.closeWindow, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"
        )
        closeWindow.keyEquivalentModifierMask = [.command, .shift]
        closeWindow.allowsKeyEquivalentWhenHidden = true
        menu.addItem(closeWindow)
        // ⌘W は選択中のタブを閉じ、タブがなければウィンドウを閉じる。受け手は AppDelegate で、項目名は状態に合わせて変わる
        menu.addItem(
            title: CloseCommandTitles.closeTab,
            action: #selector(AppDelegate.closeTabOrWindow(_:)), key: "w"
        )
        menu.addItem(.separator())
        // 受け手はワークスペースのウィンドウ
        menu.addItem(
            title: String(localized: "Save", comment: "Button in the unsaved changes alert, and the File menu item"),
            action: #selector(WorkspaceWindowController.saveDocument(_:)), key: "s"
        )
        // ⌥ を押している間だけ「保存」の代わりに出る（Xcode と同じ）
        let saveAll = NSMenuItem(
            title: String(localized: "Save All", comment: "File menu item (Option-Command-S) that saves all the files with unsaved changes in the window"),
            action: #selector(WorkspaceWindowController.saveAllEditorDocuments(_:)), keyEquivalent: "s"
        )
        saveAll.keyEquivalentModifierMask = [.command, .option]
        saveAll.isAlternate = true
        menu.addItem(saveAll)
        return menu
    }

    /// 最近使った項目を開く（WS-01）。組み立てた時点では「メニューを消去」だけを置く
    private func makeOpenRecentMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Open Recent", comment: "File menu item that shows the recent folders"))
        RecentFoldersMenuController.populateEmpty(menu)
        return menu
    }

    private func makeEditMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Edit", comment: "Menu title"))
        menu.addItem(
            title: String(localized: "Undo", comment: "Edit menu item"),
            action: Selector(("undo:")), key: "z"
        )
        menu.addItem(
            title: String(localized: "Redo", comment: "Edit menu item"),
            action: Selector(("redo:")), key: "z", modifiers: [.command, .shift]
        )
        menu.addItem(.separator())
        menu.addItem(
            title: String(localized: "Cut", comment: "Edit menu item"),
            action: #selector(NSText.cut(_:)), key: "x"
        )
        // ツリーでは項目のコピー＆ペースト（T15）。同じ名前をツリーのコンテキストメニューでも使う
        menu.addItem(title: FileCommandTitles.copy, action: #selector(NSText.copy(_:)), key: "c")
        menu.addItem(title: FileCommandTitles.paste, action: #selector(NSText.paste(_:)), key: "v")
        menu.addItem(
            title: String(localized: "Delete", comment: "Edit menu item"),
            action: #selector(NSText.delete(_:))
        )
        menu.addItem(
            title: String(localized: "Select All", comment: "Edit menu item"),
            action: #selector(NSText.selectAll(_:)), key: "a"
        )
        menu.addItem(.separator())
        // 受け手はファイルツリー（T08）。⌥⌘C は Finder の「パス名をコピー」、⌥⇧⌘C は相対パス（VS Code と同じ組み合わせ）
        menu.addItem(
            title: FileCommandTitles.copyPath,
            action: #selector(FileNavigatorViewController.copyPath(_:)), key: "c", modifiers: [.command, .option]
        )
        menu.addItem(
            title: FileCommandTitles.copyRelativePath,
            action: #selector(FileNavigatorViewController.copyRelativePath(_:)), key: "c", modifiers: [.command, .option, .shift]
        )
        menu.addItem(.separator())
        menu.addSubmenuItem(makeFindMenu())
        // TextEdit の並びのうち、コードエディタで働くもの（設計書 2.1）。スペルと文法、自動置換はエディタで切っているので置かない
        menu.addSubmenuItem(makeSpeechMenu())
        return menu
    }

    /// 編集 > スピーチ（TextEdit と同じ）。受け手は `NSTextView`（エディタ、検索バーやシートの欄）の標準のアクション
    private func makeSpeechMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Speech", comment: "Edit menu item that opens the Speech submenu"))
        menu.addItem(
            title: String(localized: "Start Speaking", comment: "Edit > Speech menu item that reads the selected text, or all the text, aloud"),
            action: #selector(NSTextView.startSpeaking(_:))
        )
        menu.addItem(
            title: String(localized: "Stop Speaking", comment: "Edit > Speech menu item"),
            action: #selector(NSTextView.stopSpeaking(_:))
        )
        return menu
    }

    /// 編集 > 検索（T19。仕様 ED-03、設計書 2.3）。項目、並び、ショートカットは TextEdit と同じ。
    ///
    /// 検索の項目は `performTextFinderAction(_:)` を `NSTextFinder.Action` のタグで送り、受け手（最初の応答者の
    /// `CodeTextView`）の標準の検証で有効・無効が決まる。フォーカスがエディタの外にあるときは、ワークスペースのウィンドウが
    /// 受けて選択中のエディタへ渡す。行へ移動の受け手はワークスペースのウィンドウ
    private func makeFindMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Find", comment: "Edit menu item that opens the Find submenu"))
        let finderActions: [(title: String, action: NSTextFinder.Action, key: String, modifiers: NSEvent.ModifierFlags)] = [
            (String(localized: "Find…", comment: "Edit > Find menu item that shows the find bar"), .showFindInterface, "f", .command),
            (String(localized: "Find and Replace…", comment: "Edit > Find menu item that shows the find bar with the replace field"), .showReplaceInterface, "f", [.command, .option]),
            (String(localized: "Find Next", comment: "Edit > Find menu item"), .nextMatch, "g", .command),
            (String(localized: "Find Previous", comment: "Edit > Find menu item"), .previousMatch, "g", [.command, .shift]),
            (String(localized: "Use Selection for Find", comment: "Edit > Find menu item that makes the selected text the search string"), .setSearchString, "e", .command),
        ]
        for entry in finderActions {
            menu.addItem(
                title: entry.title, action: #selector(NSResponder.performTextFinderAction(_:)),
                key: entry.key, modifiers: entry.modifiers, tag: entry.action.rawValue
            )
        }
        menu.addItem(
            title: String(localized: "Jump to Selection", comment: "Edit > Find menu item that scrolls the selection into the middle of the view"),
            action: #selector(NSResponder.centerSelectionInVisibleArea(_:)), key: "j"
        )
        // Xcode（ナビゲート > Jump to Line…）と TextEdit（行を選択…）の ⌘L。TextEdit と同じく検索のサブメニューに置く
        menu.addItem(
            title: LineJumpStrings.menuItem,
            action: #selector(WorkspaceWindowController.jumpToLine(_:)), key: "l"
        )
        return menu
    }

    private func makeViewMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "View", comment: "Menu title"))
        // 受け手は WorkspaceSplitViewController。項目の名前（表示／非表示）と有効・無効は NSSplitViewController の標準の検証が変える
        menu.addItem(
            title: String(localized: "Show Sidebar", comment: "View menu item. AppKit changes it to Hide Sidebar while the sidebar is shown"),
            action: #selector(NSSplitViewController.toggleSidebar(_:)), key: "s", modifiers: [.command, .control]
        )
        menu.addSubmenuItem(makeNavigatorsMenu())
        // インスペクタ（エージェントの対話パネル。T64）。Pages、Keynote と同じキー
        menu.addItem(
            title: AgentStrings.showInspector,
            action: #selector(NSSplitViewController.toggleInspector(_:)), key: "i", modifiers: [.command, .option]
        )
        menu.addItem(.separator())
        // 受け手はレスポンダチェーン上のエディタ（T10）か差分ビュー（T79）。どちらもなければ無効になる
        menu.addItem(
            title: String(localized: "Wrap Lines", comment: "View menu item that toggles line wrapping in the editor"),
            action: #selector(CodeTextView.toggleLineWrapping(_:)), key: "l", modifiers: [.command, .control, .shift]
        )
        // 受け手は応答チェーン上の差分ビュー（T42。設計書 8.2）。題名は差分ビューの検証が今のレイアウトに合わせて変える
        menu.addItem(
            title: DiffPresentation.toggleLayoutTitle(current: .sideBySide),
            action: #selector(DiffViewController.toggleDiffLayout(_:))
        )
        // 差分の移動（T45。設計書 8.2）。受け手はワークスペースのウィンドウ。テキスト編集の矢印のキー（⌘・⌥・⌃ の 1 つ）と重ねない
        let arrowModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        menu.addItem(.separator())
        menu.addItem(
            title: DiffPresentation.nextChangeTitle,
            action: #selector(WorkspaceWindowController.showNextChange(_:)), key: Self.arrowKey(NSDownArrowFunctionKey), modifiers: arrowModifiers
        )
        menu.addItem(
            title: DiffPresentation.previousChangeTitle,
            action: #selector(WorkspaceWindowController.showPreviousChange(_:)), key: Self.arrowKey(NSUpArrowFunctionKey), modifiers: arrowModifiers
        )
        menu.addItem(
            title: DiffPresentation.nextFileTitle,
            action: #selector(WorkspaceWindowController.showNextChangedFile(_:)), key: Self.arrowKey(NSRightArrowFunctionKey), modifiers: arrowModifiers
        )
        menu.addItem(
            title: DiffPresentation.previousFileTitle,
            action: #selector(WorkspaceWindowController.showPreviousChangedFile(_:)), key: Self.arrowKey(NSLeftArrowFunctionKey), modifiers: arrowModifiers
        )
        menu.addItem(.separator())
        // 明示的に置くと、AppKit は同じ項目を足さず、タイトル（フルスクリーンにする／解除する）を状態に合わせて変える
        menu.addItem(
            title: String(localized: "Enter Full Screen", comment: "View menu item"),
            action: #selector(NSWindow.toggleFullScreen(_:)), key: "f", modifiers: [.command, .control]
        )
        return menu
    }

    /// 矢印のキーのキー等価の文字
    private static func arrowKey(_ key: Int) -> String {
        String(UnicodeScalar(UInt16(key)).map(Character.init) ?? " ")
    }

    /// 表示 > ナビゲータ（T40。設計書 2.3）。受け手はワークスペースのウィンドウ。Xcode のナビゲータの切り替えと同じ数字の並び
    private func makeNavigatorsMenu() -> NSMenu {
        let menu = NSMenu(title: SourceControlStrings.navigatorsMenu)
        menu.addItem(
            title: String(localized: "Files", comment: "Name of the navigator that shows the file tree"),
            action: #selector(WorkspaceWindowController.showFileNavigator(_:)), key: "1"
        )
        menu.addItem(
            title: ChangesPresentation.navigatorTitle,
            action: #selector(WorkspaceWindowController.showChangesNavigator(_:)), key: "2"
        )
        return menu
    }

    /// ソース管理（T40。設計書 2.3 の L6）。ステージなどの受け手は「変更」ナビゲータ（一覧にフォーカスがあるとき）、
    /// リポジトリの作成の受け手はワークスペースのウィンドウ。ステージなどにキー等価は付けない
    private func makeSourceControlMenu() -> NSMenu {
        let menu = NSMenu(title: SourceControlStrings.menuTitle)
        // コミットのキーは入力欄の ⌘↩ なので、この項目にはキー等価を付けない（計画 2 の G21）
        menu.addItem(title: SourceControlStrings.commit, action: #selector(WorkspaceWindowController.showCommitMessage(_:)))
        menu.addItem(.separator())
        menu.addItem(title: SourceControlStrings.stage, action: #selector(ChangesNavigatorViewController.stageSelectedChanges(_:)))
        menu.addItem(title: SourceControlStrings.unstage, action: #selector(ChangesNavigatorViewController.unstageSelectedChanges(_:)))
        menu.addItem(title: SourceControlStrings.discard, action: #selector(ChangesNavigatorViewController.discardSelectedChanges(_:)))
        menu.addItem(.separator())
        // エディタのガターの変更マーカー（T50）。受け手はエディタの画面（本文にフォーカスがあるとき）。キー等価は付けない
        menu.addItem(title: ChangeMarkerPresentation.showChangeMenuTitle, action: #selector(DocumentViewController.showChangeForCurrentLine(_:)))
        menu.addItem(.separator())
        // リモート操作とブランチ（T48）。受け手はワークスペースのウィンドウ。キー等価は付けない（Xcode の Integrate にもない）
        menu.addItem(title: SourceControlPresentation.fetch, action: #selector(WorkspaceWindowController.fetchFromRemote(_:)))
        menu.addItem(title: SourceControlPresentation.pull, action: #selector(WorkspaceWindowController.pullFromRemote(_:)))
        // プッシュと、その代替の項目（⌥ を押している間だけ出る。計画 2 の K11）。代替は修飾キーだけが違う同じキー等価にする
        let push = NSMenuItem(title: SourceControlPresentation.push, action: #selector(WorkspaceWindowController.pushToRemote(_:)), keyEquivalent: "")
        push.keyEquivalentModifierMask = []
        menu.addItem(push)
        let forcePush = NSMenuItem(title: SourceControlPresentation.forcePush, action: #selector(WorkspaceWindowController.forcePushToRemote(_:)), keyEquivalent: "")
        forcePush.keyEquivalentModifierMask = .option
        forcePush.isAlternate = true
        menu.addItem(forcePush)
        menu.addItem(.separator())
        menu.addItem(title: SourceControlPresentation.newBranch, action: #selector(WorkspaceWindowController.createNewBranch(_:)))
        menu.addItem(.separator())
        // 進行中の操作（T49）。受け手はワークスペースのウィンドウで、名前は検証のときにいまの操作に合わせる。キー等価は付けない
        menu.addItem(
            title: OperationBannerPresentation.menuTitle(.continue, operation: nil),
            action: #selector(WorkspaceWindowController.continueInProgressOperation(_:))
        )
        menu.addItem(
            title: OperationBannerPresentation.menuTitle(.skip, operation: nil),
            action: #selector(WorkspaceWindowController.skipInProgressOperation(_:))
        )
        menu.addItem(
            title: OperationBannerPresentation.menuTitle(.abort, operation: nil),
            action: #selector(WorkspaceWindowController.abortInProgressOperation(_:))
        )
        menu.addItem(.separator())
        menu.addItem(title: SourceControlStrings.createRepository, action: #selector(WorkspaceWindowController.createGitRepository(_:)))
        return menu
    }

    /// エージェント（T64。設計書 2.1 の N7）。受け手はワークスペースのウィンドウ。エージェントのコマンドを足すタスクは
    /// ここに項目を足す。⌃⌘N は Xcode でも使っていないキー（⌘N はファイル > 新規ファイル）。停止は、進行中の操作を
    /// 止める標準のキー ⌘.（T66）。セッションの再開は ⌃⌘O（T69）。選択範囲の添付は、エージェントの項目のキーをそろえて ⌃⌘A（T66）。
    /// コメントの追加は ⌃⌘C（T71）
    private func makeAgentMenu() -> NSMenu {
        let menu = NSMenu(title: AgentStrings.menuTitle)
        menu.addItem(
            title: AgentStrings.newSession,
            action: #selector(WorkspaceWindowController.startNewAgentSession(_:)), key: "n", modifiers: [.command, .control]
        )
        // セッションの一覧と再開（T69）。⌃⌘ にそろえ、O（開く）
        menu.addItem(
            title: AgentStrings.resumeSession,
            action: #selector(WorkspaceWindowController.resumeAgentSession(_:)), key: "o", modifiers: [.command, .control]
        )
        menu.addItem(title: AgentStrings.stop, action: #selector(WorkspaceWindowController.stopAgentTurn(_:)), key: ".")
        menu.addItem(.separator())
        // 権限要求への応答（T67）。応答を待っている最初の要求に応える。⌃⌘ にそろえ、Y（許可）と ⌫（拒否）
        menu.addItem(
            title: AgentStrings.allowOnce,
            action: #selector(WorkspaceWindowController.allowAgentPermissionOnce(_:)), key: "y", modifiers: [.command, .control]
        )
        menu.addItem(
            title: AgentStrings.allowAlways,
            action: #selector(WorkspaceWindowController.allowAgentPermissionAlways(_:)), key: "y", modifiers: [.command, .control, .option]
        )
        menu.addItem(
            title: AgentStrings.deny,
            action: #selector(WorkspaceWindowController.denyAgentPermission(_:)), key: "\u{8}", modifiers: [.command, .control]
        )
        menu.addItem(.separator())
        menu.addItem(
            title: AgentStrings.addSelectionToAgent,
            action: #selector(WorkspaceWindowController.addSelectionToAgent(_:)), key: "a", modifiers: [.command, .control]
        )
        // レビューコメント（T71）。⌃⌘ にそろえ、C（コメント）
        menu.addItem(
            title: DiffCommentPresentation.addCommentTitle,
            action: #selector(WorkspaceWindowController.addReviewComment(_:)), key: "c", modifiers: [.command, .control]
        )
        return menu
    }

    private func makeWindowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window", comment: "Menu title"))
        menu.addItem(
            title: String(localized: "Minimize", comment: "Window menu item"),
            action: #selector(NSWindow.performMiniaturize(_:)), key: "m"
        )
        menu.addItem(
            title: String(localized: "Zoom", comment: "Window menu item"),
            action: #selector(NSWindow.performZoom(_:))
        )
        menu.addItem(.separator())
        // 受け手はワークスペースのウィンドウ（T11）。タブが 2 つ以上のときだけ有効。Xcode と Safari の「次のタブ」と同じキー。
        // AppKit のウインドウタブの項目（⌃⇥）とは別。「{」「}」は Shift を含む文字なので、修飾キーは ⌘ だけにする
        menu.addItem(
            title: String(localized: "Select Previous Tab", comment: "Window menu item that selects the editor tab to the left"),
            action: #selector(WorkspaceWindowController.selectPreviousEditorTab(_:)), key: "{"
        )
        menu.addItem(
            title: String(localized: "Select Next Tab", comment: "Window menu item that selects the editor tab to the right"),
            action: #selector(WorkspaceWindowController.selectNextEditorTab(_:)), key: "}"
        )
        menu.addItem(.separator())
        // ウェルカムウィンドウ（WS-04）。Xcode の「Xcode へようこそ」と同じショートカット
        menu.addItem(
            title: WelcomeStrings.windowTitle(appName: appName),
            action: #selector(AppDelegate.showWelcomeWindow(_:)), key: "1", modifiers: [.command, .shift]
        )
        menu.addItem(.separator())
        menu.addItem(
            title: String(localized: "Bring All to Front", comment: "Window menu item"),
            action: #selector(NSApplication.arrangeInFront(_:))
        )
        return menu
    }

    private func makeHelpMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Help", comment: "Menu title"))
        // 第三者のライセンス表記（NFR-18、設計書 1.1）
        menu.addItem(
            title: AcknowledgmentsWindowController.title,
            action: #selector(AppDelegate.showAcknowledgments(_:))
        )
        return menu
    }
}

private extension NSMenu {
    /// target を nil にした項目を足す。`key` は小文字で渡し、Shift は `modifiers` で指定する。
    func addItem(title: String, action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = .command, tag: Int = 0) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        item.tag = tag
        addItem(item)
    }

    /// `submenu` を開く項目を足す。
    func addSubmenuItem(_ submenu: NSMenu) {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
    }
}
