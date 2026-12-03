import Foundation
import Testing
import WorkspaceKit

/// 未保存の状態とアンドゥ（仕様 ED-01、NFR-05。設計書 8.1）。
///
/// 編集は `FakeTextBuffer.undoableReplace` で NSTextView のように文書の UndoManager に積む。
@MainActor
struct TextDocumentChangeTrackingTests {
    static let stamp = FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 0)

    private static func makeDocument(_ text: String = "one\ntwo\n") async throws -> (TextDocument, FakeTextBuffer) {
        try await TextDocumentTests.makeDocument(Array(text.utf8))
    }

    /// 写しを取って、書けたことにする
    private static func markSaved(_ document: TextDocument) async throws {
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            Issue.record("符号化できなかった")
            return
        }
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: stamp)
    }

    @Test func openedDocumentHasNoUnsavedChanges() async throws {
        let (document, _) = try await Self.makeDocument()
        #expect(!document.hasUnsavedChanges)
        #expect(document.changeCount == 0)
    }

    /// 編集で未保存になり、アンドゥで開いた時点に戻ると消え、リドゥでまた未保存になる
    @Test func undoToSavedPointClearsUnsavedState() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "x")
        #expect(document.hasUnsavedChanges)
        #expect(document.changeCount == 1)

        document.undoManager.undo()
        #expect(buffer.string == "one\ntwo\n")
        #expect(!document.hasUnsavedChanges)

        document.undoManager.redo()
        #expect(buffer.string == "xone\ntwo\n")
        #expect(document.hasUnsavedChanges)
    }

    /// 保存の後は、保存時点に戻ると未保存が消える（保存時点の前後どちらから戻っても）
    @Test func savedPointIsReachedByUndoAndRedo() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        buffer.undoableReplace(1..<1, with: "b")
        try await Self.markSaved(document)
        #expect(!document.hasUnsavedChanges)

        buffer.undoableReplace(2..<2, with: "c")
        #expect(document.hasUnsavedChanges)
        document.undoManager.undo()
        #expect(!document.hasUnsavedChanges)

        document.undoManager.undo()
        #expect(buffer.string == "aone\ntwo\n")
        #expect(document.hasUnsavedChanges)
        document.undoManager.redo()
        #expect(buffer.string == "abone\ntwo\n")
        #expect(!document.hasUnsavedChanges)
    }

    /// 保存時点より前に戻ってから新しく編集すると、保存時点にはもう戻れない（回数が同じでも内容が違う）
    @Test func newEditAfterUndoingPastSavedPointMakesItUnreachable() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        try await Self.markSaved(document)

        document.undoManager.undo()
        buffer.undoableReplace(0..<0, with: "z")
        #expect(document.changeCount == 1)
        #expect(buffer.string == "zone\ntwo\n")
        #expect(document.hasUnsavedChanges)

        document.undoManager.undo()
        #expect(document.hasUnsavedChanges)
    }

    /// 入れ子のグループは、最上位が閉じたときだけ数える
    @Test func nestedGroupsCountOnce() async throws {
        let (document, buffer) = try await Self.makeDocument()
        let undoManager = document.undoManager
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        buffer.undoableReplace(0..<0, with: "a")
        buffer.undoableReplace(1..<1, with: "b")
        undoManager.endUndoGrouping()
        #expect(document.changeCount == 1)

        undoManager.undo()
        #expect(buffer.string == "one\ntwo\n")
        #expect(!document.hasUnsavedChanges)
    }

    /// アンドゥに積まれない変更（まとめている入力の続き、IME の変換中の文字列）も未保存になる
    @Test func editOutsideUndoGroupIsUnsaved() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.replaceCharacters(in: 0..<0, with: "marked")
        #expect(document.changeCount == 0)
        #expect(document.hasUnsavedChanges)
    }

    /// 開いているグループの中の変化は、グループが閉じる前から未保存になる（NSTextView の入力はイベントの終わりに閉じる）。
    /// 閉じた後にアンドゥで戻ると消える
    @Test func editInsideOpenGroupIsUnsavedBeforeTheGroupCloses() async throws {
        let (document, buffer) = try await Self.makeDocument()
        let undoManager = document.undoManager
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        buffer.undoableReplace(0..<0, with: "a", grouped: false)
        #expect(document.changeCount == 0)
        #expect(document.hasUnsavedChanges)
        undoManager.endUndoGrouping()
        #expect(document.changeCount == 1)
        #expect(document.hasUnsavedChanges)

        undoManager.undo()
        #expect(!document.hasUnsavedChanges)
    }

    /// 開いているグループの中の変化を含む写しを書いたら、そのグループが閉じた時点が保存時点になる
    /// （閉じる前は未保存。閉じた後はアンドゥで未保存になり、リドゥで戻る）
    @Test(arguments: [false, true])
    func savingInsideAnOpenGroup(closesWhileWriting: Bool) async throws {
        let (document, buffer) = try await Self.makeDocument()
        let undoManager = document.undoManager
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        buffer.undoableReplace(0..<0, with: "a", grouped: false)
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            Issue.record("符号化できなかった")
            return
        }
        if closesWhileWriting {
            undoManager.endUndoGrouping()
        }
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: Self.stamp)
        if !closesWhileWriting {
            #expect(document.hasUnsavedChanges)
            undoManager.endUndoGrouping()
        }
        #expect(!document.hasUnsavedChanges)

        undoManager.undo()
        #expect(buffer.string == "one\ntwo\n")
        #expect(document.hasUnsavedChanges)
        undoManager.redo()
        #expect(!document.hasUnsavedChanges)
    }

    /// 開いているグループの中の写しを書いた後、グループが閉じる前にまた変わったら、書いた時点には戻れない
    @Test func editAfterSavingInsideAnOpenGroupStaysUnsaved() async throws {
        let (document, buffer) = try await Self.makeDocument()
        let undoManager = document.undoManager
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        buffer.undoableReplace(0..<0, with: "a", grouped: false)
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            Issue.record("符号化できなかった")
            return
        }
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: Self.stamp)
        buffer.undoableReplace(1..<1, with: "b", grouped: false)
        undoManager.endUndoGrouping()
        #expect(document.hasUnsavedChanges)

        // アンドゥは a と b を一緒に戻す。どちらの時点も書いた内容（a だけ）と違う
        undoManager.undo()
        #expect(document.hasUnsavedChanges)
        undoManager.redo()
        #expect(document.hasUnsavedChanges)
    }

    /// 本文の版はバッファが変わるたびに進む（閉じる確認で「保存しない」の後の変化を見つける）
    @Test func contentRevisionAdvancesOnEveryChange() async throws {
        let (document, buffer) = try await Self.makeDocument()
        let start = document.contentRevision
        buffer.replaceCharacters(in: 0..<0, with: "a")
        #expect(document.contentRevision == start + 1)
        buffer.undoableReplace(0..<0, with: "b")
        document.undoManager.undo()
        #expect(document.contentRevision == start + 3)
    }

    /// 保存の写しの後の編集は、保存が成功しても未保存のまま残る（グループが閉じる前でも）
    @Test func editsAfterSnapshotStayUnsaved() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            Issue.record("符号化できなかった")
            return
        }
        // NSTextView がグループを閉じる前（入力の途中）の変化
        let undoManager = document.undoManager
        undoManager.beginUndoGrouping()
        buffer.replaceCharacters(in: 1..<1, with: "b")
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: Self.stamp)
        #expect(document.hasUnsavedChanges)
        undoManager.endUndoGrouping()
        #expect(document.hasUnsavedChanges)
    }

    /// 書いている間に写しの時点より前に戻ってから新しく編集すると、書いた時点にはもう戻れない
    /// （アンドゥとリドゥで回数が写しのときと同じになっても、本文は書いた内容と違う）
    @Test func newEditAfterUndoingPastSnapshotWhileWritingMakesItUnreachable() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            Issue.record("符号化できなかった")
            return
        }
        document.undoManager.undo()
        buffer.undoableReplace(0..<0, with: "b")
        #expect(document.changeCount == 1)
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: Self.stamp)
        #expect(document.hasUnsavedChanges)

        document.undoManager.undo()
        #expect(document.hasUnsavedChanges)
        document.undoManager.redo()
        #expect(buffer.string == "bone\ntwo\n")
        #expect(document.hasUnsavedChanges)
    }

    /// 書いている間にアンドゥしてリドゥで戻っただけなら、書いた時点に戻れる
    @Test func undoAndRedoWhileWritingKeepsSavedPointReachable() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            Issue.record("符号化できなかった")
            return
        }
        document.undoManager.undo()
        document.undoManager.redo()
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: Self.stamp)
        // 写しの後に本文が動いたので、次に回数が動くまでは未保存として扱う
        #expect(document.hasUnsavedChanges)

        document.undoManager.undo()
        #expect(document.hasUnsavedChanges)
        document.undoManager.redo()
        #expect(buffer.string == "aone\ntwo\n")
        #expect(!document.hasUnsavedChanges)
    }

    /// 書けなかった保存では保存時点が変わらない
    @Test func failedSaveKeepsUnsavedState() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        let snapshot = document.makeSaveSnapshot()
        document.saveDidFail(snapshot)
        #expect(document.hasUnsavedChanges)
        document.undoManager.undo()
        #expect(!document.hasUnsavedChanges)
    }

    /// 写しを取るときに、入力のまとめを切る（保存の後に打った文字を新しいグループにする）
    @Test func snapshotBreaksUndoCoalescing() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        #expect(buffer.undoCoalescingBreaks == 0)
        try await Self.markSaved(document)
        #expect(buffer.undoCoalescingBreaks == 1)
    }

    /// 「UTF-8 で保存」で形式を変えると、保存するまで未保存（アンドゥで戻っても）
    @Test func changingFormatIsUnsavedUntilSaved() async throws {
        let (document, buffer) = try await Self.makeDocument()
        buffer.undoableReplace(0..<0, with: "a")
        document.changeFormat(to: .utf8)
        document.undoManager.undo()
        #expect(document.hasUnsavedChanges)

        try await Self.markSaved(document)
        #expect(!document.hasUnsavedChanges)
    }

    /// ディスクの内容を読み込み直したら、その時点が保存時点になる（T13）
    @Test func resetToDiskMarksCurrentStateAsSaved() async throws {
        let (document, buffer) = try await Self.makeDocument("old\n")
        buffer.undoableReplace(0..<0, with: "x")
        let decoded = try await TextTestSupport.decodeText(Array("new\n".utf8))
        buffer.undoableReplace(0..<buffer.length, with: "new\n")
        document.resetToDisk(decoded: decoded, diskFingerprint: DiskFingerprint(contents: Data("new\n".utf8), stamp: Self.stamp))
        #expect(!document.hasUnsavedChanges)

        // 読み込みをアンドゥすると、自分の変更に戻って未保存になる
        document.undoManager.undo()
        #expect(buffer.string == "xold\n")
        #expect(document.hasUnsavedChanges)
    }

    /// 文書ごとに UndoManager が分かれ、一方のアンドゥがもう一方に及ばない
    @Test func eachDocumentHasItsOwnUndoHistory() async throws {
        let (first, firstBuffer) = try await Self.makeDocument("a\n")
        let (second, secondBuffer) = try await Self.makeDocument("b\n")
        #expect(first.undoManager !== second.undoManager)
        firstBuffer.undoableReplace(0..<0, with: "1")
        secondBuffer.undoableReplace(0..<0, with: "2")

        first.undoManager.undo()
        #expect(firstBuffer.string == "a\n")
        #expect(secondBuffer.string == "2b\n")
        #expect(!first.hasUnsavedChanges)
        #expect(second.hasUnsavedChanges)
    }
}
