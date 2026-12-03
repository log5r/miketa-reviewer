import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// ウェルカムウィンドウ（WS-01、WS-04。設計書 2.2）。
///
/// 開くものがない起動と、ウィンドウがないときに Dock のアイコンを押したときに出す（判定は `WelcomeWindowPolicy`）。
/// ウィンドウ > MiketaReviewer へようこそ（⇧⌘1）でも出せる。フォルダを開くと `AppDelegate` が閉じる。
///
/// 中身は SwiftUI（`WelcomeView`）を `NSHostingController` で載せる（設計書 2.3 の方針）。フォルダのドロップは
/// 中身を包む `FolderDropView` が受け、フォルダでないものはドロップの前に断る。
/// AppKit の復元の対象にしない（次の起動で出すかは判定で決める）。
final class WelcomeWindowController: NSWindowController {
    /// UI テストでウェルカムウィンドウを探すための識別子（NFR-09）
    static let windowIdentifier = "welcome-window"
    /// ウィンドウの大きさ（`WelcomeView` の大きさと同じ。中身はタイトルバーの下まで広がる）
    static let contentSize = NSSize(width: WelcomeView.width, height: WelcomeView.height)

    let model: WelcomeModel

    init(model: WelcomeModel, appName: String = MainMenuBuilder.defaultAppName, bundle: Bundle = .main) {
        self.model = model
        let info = bundle.infoDictionary ?? [:]
        let rootView = WelcomeView(
            model: model,
            appName: appName,
            versionText: WelcomeStrings.versionText(
                version: info["CFBundleShortVersionString"] as? String,
                build: info["CFBundleVersion"] as? String
            )
        )
        let hostingController = NSHostingController(rootView: rootView)
        // 中身の SwiftUI の大きさ（固定）を制約にして、ウィンドウの大きさを決める
        hostingController.sizingOptions = .standardBounds
        // 中身はタイトルバーの下まで広げる（閉じるボタンは左の上に重なる。Xcode と同じ）。
        // セーフエリアを残すと、タイトルバーの高さのぶんウィンドウが高くなる
        hostingController.safeAreaRegions = []
        let dropView = FolderDropView(content: hostingController.view)
        dropView.onTargetChange = { [weak model] isTargeted in
            model?.isDropTargeted = isTargeted
        }
        dropView.onDrop = { [weak model] urls in
            model?.openDroppedFolders(urls)
        }
        let contentViewController = NSViewController()
        contentViewController.view = dropView
        contentViewController.addChild(hostingController)

        // Xcode のウェルカムウィンドウと同じく、タイトルバーを見せず、閉じるボタンだけを持つ。大きさは変えられない
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.title = WelcomeStrings.windowTitle(appName: appName)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentViewController = contentViewController
        // contentViewController を設定するとウィンドウがビューの今の大きさに合わせて変わるので、設定し直す。
        // 中身はタイトルバーの下まで広がる（fullSizeContentView）ので、内容の大きさでなくウィンドウの枠の大きさを合わせる
        window.setFrame(NSRect(origin: .zero, size: Self.contentSize), display: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        window.setAccessibilityIdentifier(Self.windowIdentifier)
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 一覧を読み直して前面に出す
    func present() {
        model.reload()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// フォルダのドロップを受けるビュー（WS-01）。中身のビューを全面に載せる。
///
/// ドラッグの間、フォルダを含むときだけ受け付けを示し（`onTargetChange`）、フォルダでないものは受け付けない。
final class FolderDropView: NSView {
    /// ドラッグが受け付けられる状態になった、外れた
    var onTargetChange: ((Bool) -> Void)?
    /// フォルダがドロップされた
    var onDrop: (([URL]) -> Void)?

    init(content: NSView) {
        super.init(frame: content.frame)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// `pasteboard` にあるフォルダ（ファイル、パッケージ、ファイルでない URL は除く）
    static func folderURLs(on pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.folder.identifier],
        ])
        return (objects as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepts = !Self.folderURLs(on: sender.draggingPasteboard).isEmpty
        onTargetChange?(accepts)
        return accepts ? .generic : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.folderURLs(on: sender.draggingPasteboard).isEmpty ? [] : .generic
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargetChange?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = Self.folderURLs(on: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        onTargetChange?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onTargetChange?(false)
    }
}
