import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// エディタ部品のテストの手助け。ビューは画面に出さないウィンドウに載せる。
@MainActor
enum EditorTestSupport {
    /// 一時ファイルに保存する設定（ユーザーの設定に触れない）
    static func makeSettings(configure: (UserDefaults) -> Void = { _ in }) -> AppSettings {
        AppSettings(userDefaults: makeUserDefaults(configure: configure))
    }

    static func makeUserDefaults(configure: (UserDefaults) -> Void = { _ in }) -> UserDefaults {
        let file = FileManager.default.temporaryDirectory
            .appending(path: "MiketaReviewerEditorTests-\(UUID().uuidString).plist", directoryHint: .notDirectory)
        let defaults = AppLaunchConfiguration.userDefaults(storedAt: file)
        configure(defaults)
        return defaults
    }

    /// `text` を UTF-8 のファイルとして開いた文書
    static func makeDocument(_ text: String) async throws -> TextDocument {
        let data = Data(text.utf8)
        guard case .text(let decoded) = try await TextFileDecoder.decode(data) else {
            Issue.record("テキストとして復号できなかった")
            throw CancellationError()
        }
        let stamp = FileStamp(modificationSeconds: 0, modificationNanoseconds: 0, size: Int64(data.count))
        return TextStorageBuffer.makeDocument(decoded: decoded, diskFingerprint: DiskFingerprint(contents: data, stamp: stamp))
    }

    /// 文書を表示したエディタ。画面に出さないウィンドウに載せ、本文を最初の応答者にする
    static func makeEditor(
        _ text: String,
        settings: AppSettings? = nil,
        size: NSSize = NSSize(width: 600, height: 400)
    ) async throws -> EditorFixture {
        let document = try await makeDocument(text)
        let editor = CodeEditorView(settings: settings ?? makeSettings())
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = editor
        editor.frame = NSRect(origin: .zero, size: size)
        editor.textView.attach(document)
        window.makeFirstResponder(editor.textView)
        return EditorFixture(window: window, editor: editor, document: document)
    }
}

/// テスト用のエディタ一式
@MainActor
struct EditorFixture {
    let window: NSWindow
    let editor: CodeEditorView
    let document: TextDocument

    var textView: CodeTextView { editor.textView }
    var text: String { textView.string }

    /// 画面に出さずに、本文の表示範囲とガターを描く。
    /// スクロールビューごと `cacheDisplay` すると本文が描かれないので（macOS 27.2 で確認）、別々に描く
    func draw() {
        editor.layoutSubtreeIfNeeded()
        for (view, rect) in [(textView as NSView, textView.visibleRect), (editor.gutter, editor.gutter.bounds)] {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { continue }
            view.cacheDisplay(in: rect, to: rep)
        }
    }

    /// `draw()` と同じ方法で本文の表示範囲を画像にする
    func renderText() -> NSBitmapImageRep? {
        let rect = textView.visibleRect
        guard let rep = textView.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        textView.cacheDisplay(in: rect, to: rep)
        return rep
    }

    /// 選択を置いてからキー操作のコマンド（Return、Tab など）を送る
    func perform(_ command: Selector, selecting range: NSRange) {
        textView.setSelectedRange(range)
        textView.doCommand(by: command)
    }
}

/// 文書ごとの UndoManager を返す delegate（T12 の構成を模す）
@MainActor
final class UndoManagerProvidingDelegate: NSObject, NSTextViewDelegate {
    let undoManager = UndoManager()

    func undoManager(for view: NSTextView) -> UndoManager? {
        undoManager
    }
}

/// レイアウトした文字（グリフ）の数を数える。表示範囲の外をレイアウトしていないことの確認に使う
@MainActor
final class LayoutCounter: NSObject, NSLayoutManagerDelegate {
    private(set) var laidOutGlyphs = 0
    /// レイアウトした最大のグリフの位置
    private(set) var maximumGlyphIndex = 0

    func reset() {
        laidOutGlyphs = 0
        maximumGlyphIndex = 0
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        laidOutGlyphs += glyphRange.length
        maximumGlyphIndex = max(maximumGlyphIndex, NSMaxRange(glyphRange))
        return false
    }
}
