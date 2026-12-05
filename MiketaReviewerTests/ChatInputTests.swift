import AgentKit
import AppKit
import DiffCore
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 対話パネルの入力欄、メンション、参照の添付（設計書 2.3。AG-03、AG-04、AG-05、FT-07、DF-16。T66）
@MainActor
final class ChatInputTests {
    private let temporaryDirectory: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        temporaryDirectory = base.appending(path: "ChatInputTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        for path in ["Sources/main.swift", "Sources/Model/Item.swift", "My Docs/read me.md"] {
            let url = temporaryDirectory.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("a\nb\n".utf8).write(to: url)
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeSource(matches: [String] = []) -> ChatMentionSource {
        ChatMentionSource(rootURL: temporaryDirectory) { _, _ in
            matches.compactMap(WorkspacePath.init)
        }
    }

    // MARK: - 送るキー（AG-04）

    /// 送るキーの 2 つの設定。Return で送る設定では ⇧Return と ⌥Return で改行し、⌘Return でも送る。
    /// ⌘Return で送る設定では Return と ⇧Return は改行
    @Test func returnActionFollowsTheSendKeySetting() {
        typealias Input = ChatInputTextView
        #expect(Input.returnAction(modifiers: [], sendKey: .return, hasMarkedText: false) == .send)
        #expect(Input.returnAction(modifiers: .command, sendKey: .return, hasMarkedText: false) == .send)
        #expect(Input.returnAction(modifiers: .shift, sendKey: .return, hasMarkedText: false) == .newline)
        #expect(Input.returnAction(modifiers: .option, sendKey: .return, hasMarkedText: false) == .newline)

        #expect(Input.returnAction(modifiers: [], sendKey: .commandReturn, hasMarkedText: false) == .newline)
        #expect(Input.returnAction(modifiers: .shift, sendKey: .commandReturn, hasMarkedText: false) == .newline)
        #expect(Input.returnAction(modifiers: .command, sendKey: .commandReturn, hasMarkedText: false) == .send)
        // 修飾キー以外の印（数字キーパッドなど）は見ない
        #expect(Input.returnAction(modifiers: [.numericPad], sendKey: .return, hasMarkedText: false) == .send)
    }

    /// 変換中の文字があれば、どちらの設定でも Return で送らない（確定に使う）
    @Test(arguments: AgentSendKey.allCases)
    func returnDuringIMECompositionDoesNotSend(sendKey: AgentSendKey) {
        #expect(ChatInputTextView.returnAction(modifiers: [], sendKey: sendKey, hasMarkedText: true) == .newline)
        #expect(ChatInputTextView.returnAction(modifiers: .command, sendKey: sendKey, hasMarkedText: true) == .newline)

        let input = ChatInputTextView()
        input.sendKey = { sendKey }
        var submitted = 0
        input.onSubmit = { submitted += 1 }
        input.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(input.hasMarkedText())
        input.insertNewline(nil)
        #expect(submitted == 0)
    }

    /// 修飾キーのない Return（`insertNewline(_:)`）は、設定に従って送るか改行する
    @Test func plainReturnSendsOrInsertsANewlineByTheSetting() {
        let input = ChatInputTextView()
        var submitted = 0
        input.onSubmit = { submitted += 1 }
        input.string = "Hi"
        input.setSelectedRange(NSRange(location: 2, length: 0))

        input.sendKey = { .return }
        input.insertNewline(nil)
        #expect(submitted == 1)
        #expect(input.string == "Hi")

        input.sendKey = { .commandReturn }
        input.insertNewline(nil)
        #expect(submitted == 1)
        #expect(input.string == "Hi\n")
    }

    @Test func sendKeySettingDefaultsToReturnAndRoundTrips() {
        let defaults = EditorTestSupport.makeUserDefaults()
        let settings = AppSettings(userDefaults: defaults)
        #expect(settings.agentSendKey == .return)
        settings.agentSendKey = .commandReturn
        #expect(defaults.string(forKey: AppSettings.Key.agentSendKey) == "commandReturn")
        #expect(AppSettings(userDefaults: defaults).agentSendKey == .commandReturn)

        let unknown = EditorTestSupport.makeSettings { $0.set("enter", forKey: AppSettings.Key.agentSendKey) }
        #expect(unknown.agentSendKey == .return)
    }

    // MARK: - メンション（AG-05）

    /// 補完の候補は、一致したファイルを順に並べ、その後に名前の合う親のフォルダを並べる。空白を含むパスは引用符で囲む
    @Test func mentionCompletionsListFilesThenFolders() async {
        let source = makeSource(matches: ["Sources/Model/Item.swift", "Sources/main.swift", "My Docs/read me.md"])
        let items = await source.completions(for: "model")
        #expect(items == ["Sources/Model/Item.swift", "Sources/main.swift", "\"My Docs/read me.md\"", "Sources/Model/"])
        #expect(await source.completions(for: "") == [])
    }

    /// メンションのうち、ワークスペースにあるファイルとフォルダを参照にする。ないパスは文字のまま送る
    @Test func mentionsBecomeReferencesWhenTheyExist() {
        let source = makeSource()
        #expect(source.resolve("Sources") == true)
        #expect(source.resolve("Sources/main.swift") == false)
        #expect(source.resolve("Missing.swift") == nil)
        #expect(source.resolve("../outside") == nil)

        let contents = source.contents(of: "Look at @Sources/main.swift#L2 and @Sources/ and @\"My Docs/read me.md\", not @Missing.swift")
        #expect(contents == [
            .text("Look at "),
            .reference(FileReference(path: "Sources/main.swift", lines: 2...2)),
            .text(" and "),
            .reference(FileReference(path: "Sources", isDirectory: true)),
            .text(" and "),
            .reference(FileReference(path: "My Docs/read me.md")),
            .text(", not @Missing.swift"),
        ])
    }

    /// 参照を入れると、入力欄と同じ形のメンションになり、前後の語との間に空白を入れる
    @Test func insertingReferencesAddsMentionsSeparatedBySpaces() {
        let input = ChatInputTextView()
        input.string = "Fix"
        input.setSelectedRange(NSRange(location: 3, length: 0))
        input.insertReferences([
            FileReference(path: "Sources/main.swift", lines: 3...10),
            FileReference(path: "My Docs", isDirectory: true),
        ])
        #expect(input.string == "Fix @Sources/main.swift#L3-10 @\"My Docs/\" ")

        input.insertReferences([FileReference(path: "a.swift")], at: 0)
        #expect(input.string == "@a.swift Fix @Sources/main.swift#L3-10 @\"My Docs/\" ")
    }

    // MARK: - ドラッグ（FT-07）

    /// ツリーの項目のドラッグは、ワークスペースにある項目を参照として受け付ける
    @Test func dragFromTheTreeIsAcceptedAsReferences() {
        let source = makeSource()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChatInputTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([
            FileTreePasteboard.draggingItem(for: WorkspacePath("Sources")!, url: temporaryDirectory.appending(path: "Sources")),
            FileTreePasteboard.draggingItem(for: WorkspacePath("Sources/main.swift")!, url: temporaryDirectory.appending(path: "Sources/main.swift")),
            FileTreePasteboard.draggingItem(for: WorkspacePath("Gone.swift")!, url: temporaryDirectory.appending(path: "Gone.swift")),
        ])
        #expect(source.references(in: pasteboard) == [
            FileReference(path: "Sources", isDirectory: true),
            FileReference(path: "Sources/main.swift"),
        ])
    }

    /// ほかのウィンドウ（別のワークスペース）のツリーの項目は、同じ相対パスのファイルがあっても受け付けない
    @Test func dragFromAnotherWorkspaceTreeIsNotAccepted() {
        let source = makeSource()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChatInputTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let otherRoot = URL(filePath: "/tmp/OtherWorkspace-\(UUID().uuidString)", directoryHint: .isDirectory)
        pasteboard.writeObjects([
            FileTreePasteboard.draggingItem(for: WorkspacePath("Sources/main.swift")!, url: otherRoot.appending(path: "Sources/main.swift")),
        ])
        #expect(source.references(in: pasteboard).isEmpty)
    }

    /// Finder からのファイル URL は、ワークスペースの中のものだけを受け付ける。外だけなら受け付けない
    @Test func dragFromFinderAcceptsOnlyFilesInTheWorkspace() {
        let source = makeSource()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ChatInputTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        FileTreePasteboard.writeFileURLs([
            temporaryDirectory.appending(path: "My Docs/read me.md"),
            URL(filePath: "/etc/hosts"),
        ], to: pasteboard)
        #expect(source.references(in: pasteboard) == [FileReference(path: "My Docs/read me.md")])

        FileTreePasteboard.writeFileURLs([URL(filePath: "/etc/hosts")], to: pasteboard)
        #expect(source.references(in: pasteboard).isEmpty)
        pasteboard.clearContents()
        pasteboard.setString("text", forType: .string)
        #expect(source.references(in: pasteboard).isEmpty)
    }

    // MARK: - 選択範囲（AG-05、DF-16）

    /// エディタの選択の行（1 始まり）。選択がなければファイル全体。選択の終わりが行の先頭なら、その行は含めない
    @Test func editorSelectionBecomesLineRange() {
        let index = LineIndex("one\ntwo\nthree\nfour\n")
        #expect(AgentSelectionLines.lines(of: NSRange(location: 0, length: 0), in: index) == nil)
        #expect(AgentSelectionLines.lines(of: NSRange(location: 5, length: 1), in: index) == 2...2)
        // 2 行目の先頭から 4 行目の先頭まで（3 行目の終わりの改行を含む）
        #expect(AgentSelectionLines.lines(of: NSRange(location: 4, length: 10), in: index) == 2...3)
        #expect(AgentSelectionLines.lines(of: NSRange(location: 0, length: 19), in: index) == 1...4)
    }

    /// 差分の文字の選択は、かかる表の行にする。終わりが行の先頭なら、その行は含めない
    @Test func diffTextSelectionBecomesTableRows() {
        func selection(_ anchor: (Int, Int), _ head: (Int, Int)) -> DiffTextSelection {
            DiffTextSelection(
                column: .right, anchor: DiffTextPosition(row: anchor.0, offset: anchor.1), head: DiffTextPosition(row: head.0, offset: head.1)
            )
        }
        #expect(AgentSelectionLines.tableRows(of: selection((3, 2), (3, 2))) == nil)
        #expect(AgentSelectionLines.tableRows(of: selection((3, 2), (3, 5))) == 3...3)
        #expect(AgentSelectionLines.tableRows(of: selection((5, 4), (2, 1))) == 2...5)
        #expect(AgentSelectionLines.tableRows(of: selection((2, 0), (4, 0))) == 2...3)
        #expect(AgentSelectionLines.tableRows(of: selection((2, 3), (3, 0))) == 2...2)
    }

    /// 差分の選択した行は、新しい側の行番号にする。削除の行だけなら nil（ファイル全体）
    @Test func diffSelectionUsesTheNewSide() {
        #expect(AgentSelectionLines.lines(ofNewSideOf: [.context(old: 3, new: 4), .removed(old: 4), .added(new: 5)]) == 5...6)
        #expect(AgentSelectionLines.lines(ofNewSideOf: [.pair(old: 2, new: nil), .pair(old: 3, new: 9)]) == 10...10)
        #expect(AgentSelectionLines.lines(ofNewSideOf: [.removed(old: 1), .fileHeader]) == nil)
    }
}
