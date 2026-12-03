import AppKit
@testable import MiketaReviewer
import Testing

/// エディタのメニュー項目（設計書 2.1。仕様 ED-02、NFR-08）。
@MainActor
struct EditorMenuTests {
    private let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()

    @Test func viewMenuHasWrapLines() throws {
        let viewMenu = try #require(mainMenu.menu.items[3].submenu)
        let item = try #require(viewMenu.items.first { $0.action == #selector(CodeTextView.toggleLineWrapping(_:)) })
        #expect(item.title == String(localized: "Wrap Lines"))
        #expect(item.keyEquivalent == "l")
        #expect(item.keyEquivalentModifierMask == [.command, .control, .shift])
        #expect(item.target == nil)
    }

    /// エディタがレスポンダチェーンにないときは、受け手がないので無効になる
    @Test func wrapLinesHasNoTargetWithoutAnEditor() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSView()
        window.contentView = view
        window.makeFirstResponder(view)
        #expect(!view.tryToPerform(#selector(CodeTextView.toggleLineWrapping(_:)), with: nil))
    }
}
