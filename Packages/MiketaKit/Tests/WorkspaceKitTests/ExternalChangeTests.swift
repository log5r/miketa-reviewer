import Foundation
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }

/// 外部変更の反映（設計 2.5。仕様 ED-04、FT-04、NFR-05）。
///
/// 監視の変化は `workspaceDidChange(_:)` に直接渡し、`waitForPendingDiskChecks()` で照合を待つ（時刻に依らない）。
@MainActor
struct ExternalChangeTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    private func makeDocuments() -> OpenDocuments {
        OpenDocuments(content: contents, makeTextDocument: factory.make)
    }

    /// `string` のファイルを固定のタブで開き、読み終えるまで待つ
    private func open(_ name: String, _ string: String, in documents: OpenDocuments) async throws -> (OpenDocument, TextDocument, FakeTextBuffer) {
        contents.setFile(name, string)
        let document = documents.open(path(name), presentation: .pinned)
        await documents.waitForPendingLoads()
        let text = try #require(document.textDocument)
        let buffer = try #require(text.buffer as? FakeTextBuffer)
        return (document, text, buffer)
    }

    /// 監視の変化を渡し、照合が落ち着くまで待つ
    private func deliver(_ paths: String..., to documents: OpenDocuments) async {
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet(paths.map(item))))
        await documents.waitForPendingDiskChecks()
    }

    // MARK: - 未変更の文書の読み直し（FT-04）

    /// 未変更の文書は、ディスクの内容に読み直される。文書（バッファ）は作り直さず、指紋はディスクのものになる
    @Test func cleanDocumentIsReloaded() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\ntwo\n", in: documents)
        contents.setFile("a.txt", "one\nTWO\nthree\n", modificationSeconds: 50)

        await deliver("a.txt", to: documents)

        #expect(buffer.string == "one\nTWO\nthree\n")
        #expect(document.textDocument === text)
        #expect(factory.madeTexts.count == 1)
        #expect(!document.hasUnsavedChanges)
        #expect(document.diskStatus == .present)
        // イベントでまとめる設定でも、置き換えのグループは閉じている（実行ループを待たずに未保存でない）
        #expect(text.undoManager.groupsByEvent)
        #expect(text.undoManager.groupingLevel == 0)
        #expect(text.undoManager.canUndo)
        let stamp = try #require(contents.currentStamp(of: "a.txt"))
        #expect(text.diskFingerprint == DiskFingerprint(contents: Data("one\nTWO\nthree\n".utf8), stamp: stamp))
        #expect(text.lineIndex.lineCount == 4)
        // 次の保存は、読み直した後のスタンプを前提にする
        buffer.undoableReplace(0..<0, with: "X")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.writes.map(\.precondition) == [.unchanged(stamp)])
    }

    /// 読み直しは差の範囲だけを置き換え、形式（エンコーディング、改行コード）も読み直す
    @Test func reloadReplacesOnlyTheDifferenceAndAdoptsTheFormat() async throws {
        let documents = makeDocuments()
        let (_, text, buffer) = try await open("a.txt", "head\nmiddle\ntail\n", in: documents)
        contents.setFile("a.txt", bytes: [0xEF, 0xBB, 0xBF] + Array("head\nMIDDLE\ntail\n".utf8), modificationSeconds: 50)

        await deliver("a.txt", to: documents)

        #expect(buffer.string == "head\nMIDDLE\ntail\n")
        #expect(text.format.hasByteOrderMark)
        // 本文の同じ部分は置き換えていない（アンドゥで戻る範囲が差だけ）
        text.undoManager.undo()
        #expect(buffer.string == "head\nmiddle\ntail\n")
    }

    /// 自動の読み直しはアンドゥできる編集で、アンドゥすると読み直す前に戻って未保存になる（暫定。設計 2.5、11 章）
    @Test func automaticReloadCanBeUndone() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        contents.setFile("a.txt", "two\n", modificationSeconds: 50)
        await deliver("a.txt", to: documents)

        text.undoManager.undo()

        #expect(buffer.string == "one\n")
        #expect(document.hasUnsavedChanges)
        text.undoManager.redo()
        #expect(buffer.string == "two\n")
        #expect(!document.hasUnsavedChanges)
    }

    /// 自動の読み直しではプレビューを固定にしない。読み直しのアンドゥは利用者の編集なので固定にする（ED-10）
    @Test func automaticReloadKeepsPreviewButItsUndoPinsIt() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\n")
        let document = documents.open(path("a.txt"), presentation: .preview)
        await documents.waitForPendingLoads()
        contents.setFile("a.txt", "two\n", modificationSeconds: 50)

        await deliver("a.txt", to: documents)

        #expect(document.isPreview)
        #expect(document.textDocument?.buffer.string == "two\n")
        document.textDocument?.undoManager.undo()
        #expect(!document.isPreview)
    }

    /// まだ読んでいない文書は照合しない（選ばれたときに読む）
    @Test func notLoadedDocumentIsNotChecked() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\n")
        contents.setFile("b.txt", "b\n")
        let state = OpenDocumentsState(
            tabs: [OpenDocumentTabState(path: path("a.txt"), isPreview: false), OpenDocumentTabState(path: path("b.txt"), isPreview: false)],
            selectedPath: path("a.txt")
        )
        await documents.restore(state)
        await documents.waitForPendingLoads()
        let readsBefore = contents.reads
        let stampsBefore = contents.stamps

        contents.setFile("b.txt", "B\n", modificationSeconds: 50)
        await deliver("b.txt", to: documents)

        #expect(contents.reads == readsBefore)
        #expect(contents.stamps == stampsBefore)
        #expect(documents.document(at: path("b.txt"))?.diskStatus == .present)
    }

    /// 読み込み中に届いた変化は、読み終えてから照合する
    @Test func changeDuringLoadIsCheckedAfterLoad() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "old\n")
        contents.hold("a.txt")
        let document = documents.open(path("a.txt"), presentation: .pinned)
        await contents.waitUntilHeld("a.txt")
        // 読み込みが止まっている間に、外で書き換わった（読み込みは書き換わった後の中身を返す）
        contents.setFile("a.txt", "new\n", modificationSeconds: 50)
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        contents.release("a.txt")
        await documents.waitForPendingLoads()
        await documents.waitForPendingDiskChecks()

        #expect(document.textDocument?.buffer.string == "new\n")
        #expect(document.diskStatus == .present)
        // 読み終えた後に 1 回だけスタンプを確かめ、同じなので読み直さない
        #expect(contents.reads == [path("a.txt")])
        #expect(contents.stamps == [path("a.txt")])
    }

    /// 関係のないパスの変化と `.repository` では照合しない。配下を含む変化（`.subtree`）では照合する
    @Test func onlyChangesAffectingTheDocumentAreChecked() async throws {
        let documents = makeDocuments()
        let (_, _, buffer) = try await open("dir/a.txt", "one\n", in: documents)
        contents.setFile("dir/a.txt", "two\n", modificationSeconds: 50)

        documents.workspaceDidChange(.repository)
        await deliver("other.txt", to: documents)
        #expect(contents.stamps.isEmpty)
        #expect(buffer.string == "one\n")

        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([FileSystemEvent(path: path("dir"), scope: .subtree)])))
        await documents.waitForPendingDiskChecks()
        #expect(buffer.string == "two\n")
    }

    /// テキストでない文書（バイナリ）は、確かめずに読み直す
    @Test func binaryDocumentIsReloadedSilently() async throws {
        let documents = makeDocuments()
        contents.setFile("data.bin", bytes: [0x00, 0x01, 0x02])
        let document = documents.open(path("data.bin"), presentation: .pinned)
        await documents.waitForPendingLoads()
        guard case .binary = document.content else {
            Issue.record("バイナリとして開かなかった")
            return
        }
        contents.setFile("data.bin", "now text\n", modificationSeconds: 50)

        await deliver("data.bin", to: documents)

        #expect(document.textDocument?.buffer.string == "now text\n")
        #expect(!document.hasUnsavedChanges)
    }

    // MARK: - 自分の保存（NFR-05）

    /// 自分の保存による変化では、読み直しもしないし、衝突にもしない（スタンプが記録と同じなので読まない）
    @Test func ownSaveDoesNotTriggerReloadOrConflict() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        let readsAfterSave = contents.reads

        await deliver("a.txt", to: documents)

        #expect(contents.reads == readsAfterSave)
        #expect(buffer.string == "Xone\n")
        #expect(!document.hasUnsavedChanges)
        #expect(document.diskStatus == .present)
        #expect(text.undoManager.canUndo)
        text.undoManager.undo()
        #expect(buffer.string == "one\n")   // 読み直しをアンドゥに積んでいない
    }

    /// 保存の途中に届いた変化は、保存が終わってから、書いた直後の指紋で照合する
    @Test func changeDuringSaveIsCheckedAfterTheSave() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.holdWrites("a.txt")
        let save = Task { await documents.save(document, unrepresentableCharacters: .doNotSave) }
        await contents.waitUntilWriteHeld("a.txt")

        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        #expect(contents.stamps.isEmpty)   // 保存が終わるまで照合しない
        contents.releaseWrites("a.txt")
        #expect(await save.value == .saved)
        await documents.waitForPendingDiskChecks()

        #expect(contents.stamps == [path("a.txt")])
        #expect(contents.reads == [path("a.txt")])
        #expect(buffer.string == "Xone\n")
        #expect(!document.hasUnsavedChanges)
        #expect(document.diskStatus == .present)
    }

    /// 自分の保存の後に外で書き換えられたら、それは外部の変更として読み直す
    @Test func externalChangeAfterOwnSaveIsReloaded() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        contents.setFile("a.txt", "agent\n", modificationSeconds: 500)

        await deliver("a.txt", to: documents)

        #expect(buffer.string == "agent\n")
        #expect(!document.hasUnsavedChanges)
    }

    // MARK: - 内容が同じ変化

    /// 内容が同じ変化（更新時刻だけが変わる）では、未変更でも未保存でも何もしない。指紋のスタンプはディスクのものになる
    @Test(arguments: [false, true])
    func metadataOnlyChangeDoesNothing(hasUnsavedChanges: Bool) async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        if hasUnsavedChanges {
            buffer.undoableReplace(0..<0, with: "X")
        }
        let canUndo = text.undoManager.canUndo
        contents.setFile("a.txt", "one\n", modificationSeconds: 50)

        await deliver("a.txt", to: documents)

        #expect(buffer.string == (hasUnsavedChanges ? "Xone\n" : "one\n"))
        #expect(text.undoManager.canUndo == canUndo)
        #expect(document.hasUnsavedChanges == hasUnsavedChanges)
        #expect(document.diskStatus == .present)
        let stamp = try #require(contents.currentStamp(of: "a.txt"))
        #expect(text.diskFingerprint.stamp == stamp)
    }

    /// 保存の前提が更新時刻だけ違ったら、内容を確かめて 1 回だけ書き直す（変化が届く前の保存）
    @Test func saveRetriesWhenOnlyTheModificationTimeChanged() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.setFile("a.txt", "one\n", modificationSeconds: 50)

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.data(at: "a.txt") == Data("Xone\n".utf8))
        #expect(document.diskStatus == .present)
    }

    // MARK: - 衝突（ED-04）

    /// 未保存の文書は、外で書き換えられると衝突の状態になる。本文は変えない
    @Test func unsavedDocumentBecomesConflicted() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)

        await deliver("a.txt", to: documents)

        #expect(document.diskStatus == .conflict)
        #expect(buffer.string == "Xone\n")
        #expect(document.hasUnsavedChanges)
        // 衝突の間の保存はディスクを上書きしない
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .conflict)
        #expect(contents.data(at: "a.txt") == Data("agent\n".utf8))
    }

    /// 衝突の後にアンドゥで未保存でなくなっても、読み直さずに衝突のままにする（利用者が選ぶまで）
    @Test func conflictedDocumentIsNotReloadedAutomatically() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        await deliver("a.txt", to: documents)
        text.undoManager.undo()

        contents.setFile("a.txt", "agent again\n", modificationSeconds: 60)
        await deliver("a.txt", to: documents)

        #expect(document.diskStatus == .conflict)
        #expect(buffer.string == "one\n")
    }

    /// 照合でディスクを読んでいる間に編集されたら、読み直さずに衝突にする
    @Test func editDuringCheckTurnsIntoConflict() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        contents.hold("a.txt")
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await contents.waitUntilHeld("a.txt")

        buffer.undoableReplace(0..<0, with: "X")
        contents.release("a.txt")
        await documents.waitForPendingDiskChecks()

        #expect(document.diskStatus == .conflict)
        #expect(buffer.string == "Xone\n")
    }

    /// 照合の途中に続けて届いた変化は、終わった後に 1 回だけ照合し直す（短い間隔の書き換えでちらつかない）
    @Test func changesDuringCheckAreCoalescedIntoOneRecheck() async throws {
        let documents = makeDocuments()
        let (_, _, buffer) = try await open("a.txt", "one\n", in: documents)
        contents.setFile("a.txt", "two\n", modificationSeconds: 50)
        contents.hold("a.txt")
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await contents.waitUntilHeld("a.txt")

        for (index, text) in ["three\n", "four\n", "five\n"].enumerated() {
            contents.setFile("a.txt", text, modificationSeconds: 60 + Int64(index))
            documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        }
        contents.release("a.txt")
        await documents.waitForPendingDiskChecks()

        #expect(buffer.string == "five\n")
        // 照合は最初の 1 回と、まとめた 1 回だけ。止めていた読み込みは最後の中身を返したので、2 回目はスタンプが同じで読まない
        #expect(contents.stamps.count == 2)
        #expect(contents.reads.count == 2)
    }

    /// 「ディスクの内容を読み込む」の後にアンドゥすると、自分の変更に戻って未保存になる（ED-04、計画 8 章 B8）
    @Test func reloadFromDiskCanBeUndoneToLocalChanges() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        await deliver("a.txt", to: documents)

        #expect(await documents.reloadFromDisk(document) == .reloaded)
        #expect(buffer.string == "agent\n")
        #expect(!document.hasUnsavedChanges)
        #expect(document.diskStatus == .present)

        text.undoManager.undo()
        #expect(buffer.string == "Xone\n")
        #expect(document.hasUnsavedChanges)
        // 戻した自分の変更は、読み込んだ内容を前提に保存できる（ディスクを上書きする）
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.data(at: "a.txt") == Data("Xone\n".utf8))
    }

    /// 読み込もうとしたらテキストでなかった、なかったときは本文を変えない
    @Test func reloadFromDiskReportsNotTextAndMissing() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")

        contents.setFile("a.txt", bytes: [0x00, 0x01, 0x02], modificationSeconds: 50)
        #expect(await documents.reloadFromDisk(document) == .notText)
        #expect(buffer.string == "Xone\n")

        contents.remove("a.txt")
        #expect(await documents.reloadFromDisk(document) == .missing)
        #expect(buffer.string == "Xone\n")
        #expect(document.diskStatus == .missing)
    }

    /// 「自分の変更を保持」で衝突が解け、次の保存はディスクを上書きする。保存するまで未保存のまま
    @Test func keepLocalChangesOverwritesOnNextSave() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        await deliver("a.txt", to: documents)

        await documents.keepLocalChanges(document)

        #expect(document.diskStatus == .present)
        #expect(buffer.string == "Xone\n")
        #expect(document.hasUnsavedChanges)
        // アンドゥで開いたときの本文に戻っても、ディスクとは違うので未保存
        text.undoManager.undo()
        #expect(document.hasUnsavedChanges)
        text.undoManager.redo()
        let diskStamp = try #require(contents.currentStamp(of: "a.txt"))
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.writes.last?.precondition == .unchanged(diskStamp))
        #expect(contents.data(at: "a.txt") == Data("Xone\n".utf8))
        #expect(!document.hasUnsavedChanges)
    }

    /// 手で保存したときの衝突・ないことも、文書の状態に写す（T12 の保存の結果）
    @Test func manualSaveResultsAreReflectedInDiskStatus() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")

        contents.setFile("a.txt", "agent\n", modificationSeconds: 50)
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .conflict)
        #expect(document.diskStatus == .conflict)

        contents.remove("a.txt")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .missing)
        #expect(document.diskStatus == .missing)
    }

    // MARK: - ディスク上にない（ED-04）

    /// ファイルが削除されると、未変更でも未保存でもタブは残り、ディスク上にない状態になる。本文は変えない
    @Test(arguments: [false, true])
    func deletedFileKeepsTheTabAsMissing(hasUnsavedChanges: Bool) async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        if hasUnsavedChanges {
            buffer.undoableReplace(0..<0, with: "X")
        }
        contents.remove("a.txt")

        await deliver("a.txt", to: documents)

        #expect(documents.documents.map(\.path) == [path("a.txt")])
        #expect(document.diskStatus == .missing)
        #expect(document.textDocument != nil)
        #expect(buffer.string == (hasUnsavedChanges ? "Xone\n" : "one\n"))
        #expect(document.hasUnsavedChanges == hasUnsavedChanges)
        // ディスク上にない文書の保存は作り直さない
        if hasUnsavedChanges {
            #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .missing)
            #expect(contents.data(at: "a.txt") == nil)
        }
    }

    /// 外部での名前変更は、元のパスの削除と新しいパスの作成として扱う（新しいパスのタブは開かない）
    @Test func externalRenameIsDeletionAndCreation() async throws {
        let documents = makeDocuments()
        let (document, _, _) = try await open("a.txt", "one\n", in: documents)
        contents.remove("a.txt")
        contents.setFile("b.txt", "one\n", modificationSeconds: 50)

        await deliver("a.txt", "b.txt", to: documents)

        #expect(document.diskStatus == .missing)
        #expect(document.path == path("a.txt"))
        #expect(documents.documents.map(\.path) == [path("a.txt")])
    }

    /// なくなったファイルが元のパスに戻れば、ディスク上にある状態に戻る（中身が違えば読み直す）
    @Test func restoredFileIsPresentAgain() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        contents.remove("a.txt")
        await deliver("a.txt", to: documents)

        contents.setFile("a.txt", "restored\n", modificationSeconds: 50)
        await deliver("a.txt", to: documents)

        #expect(document.diskStatus == .present)
        #expect(buffer.string == "restored\n")
    }

    /// 「保存して作り直す」で、未保存の変更がなくても元のパスに書く（なければ作る前提）
    @Test(arguments: [false, true])
    func recreateWritesToTheOriginalPath(hasUnsavedChanges: Bool) async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("dir/a.txt", "one\n", in: documents)
        if hasUnsavedChanges {
            buffer.undoableReplace(0..<0, with: "X")
        }
        contents.remove("dir/a.txt")
        await deliver("dir/a.txt", to: documents)

        #expect(await documents.recreate(document, unrepresentableCharacters: .doNotSave) == .saved)

        let expected = hasUnsavedChanges ? "Xone\n" : "one\n"
        #expect(contents.data(at: "dir/a.txt") == Data(expected.utf8))
        #expect(contents.writes.map(\.precondition) == [.absent])
        #expect(document.diskStatus == .present)
        #expect(!document.hasUnsavedChanges)
        let stamp = try #require(contents.currentStamp(of: "dir/a.txt"))
        #expect(text.diskFingerprint.stamp == stamp)
    }

    /// 作り直そうとしたら既にファイルがあったときは書かず、照合して状態を決める
    @Test func recreateDoesNotOverwriteAnExistingFile() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.remove("a.txt")
        await deliver("a.txt", to: documents)
        contents.setFile("a.txt", "someone else\n", modificationSeconds: 50)

        #expect(await documents.recreate(document, unrepresentableCharacters: .doNotSave) == .conflict)
        await documents.waitForPendingDiskChecks()

        #expect(contents.writes.isEmpty)
        #expect(contents.data(at: "a.txt") == Data("someone else\n".utf8))
        #expect(document.diskStatus == .conflict)
        #expect(buffer.string == "Xone\n")
    }

    /// 作り直しで親のフォルダがなければ（ホストが見つからないと返す）、書けなかったことを返す。フォルダは作らない
    @Test func recreateWithoutParentFolderFails() async throws {
        let documents = makeDocuments()
        let (document, _, _) = try await open("dir/a.txt", "one\n", in: documents)
        contents.remove("dir/a.txt")
        contents.setWriteFailure(.itemNotFound(path("dir/a.txt")), for: "dir/a.txt")
        await deliver("dir/a.txt", to: documents)

        #expect(await documents.recreate(document, unrepresentableCharacters: .doNotSave) == .failed(.itemNotFound(path("dir/a.txt"))))
        #expect(document.diskStatus == .missing)
    }

    /// 照合の途中でタブが閉じられたら、結果を捨てる
    @Test func closingDuringCheckDiscardsTheResult() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        contents.setFile("a.txt", "two\n", modificationSeconds: 50)
        contents.hold("a.txt")
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await contents.waitUntilHeld("a.txt")

        documents.close(document)
        contents.release("a.txt")
        await documents.waitForPendingDiskChecks()

        #expect(buffer.string == "one\n")
        #expect(document.diskStatus == .present)
    }

    // MARK: - セッションからの振り分け（設計 2.5、3.4）

    /// セッションは監視の変化を、ファイルツリーの次に開いている文書へ渡す
    @Test func sessionDeliversWatchedChangesToOpenDocuments() async throws {
        let host = FakeWorkspaceHost(fileContents: contents)
        let clock = ManualClock()
        let session = WorkspaceSession(
            rootURL: URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory),
            host: host, clock: clock, makeTextDocument: factory.make
        )
        host.addFile("a.txt")
        contents.setFile("a.txt", "one\n")
        // 監視を始めた後にルートを読むので、ルートの一覧に届いたら監視の流れはできている
        host.hold("")
        session.start()
        await host.waitUntilHeld("")
        host.release("")
        await session.fileTree.waitForPendingLoads()
        let document = session.documents.open(path("a.txt"), presentation: .pinned)
        await session.documents.waitForPendingLoads()
        // 後から足した受け手に届いたときには、開いている文書は受け取り済み（照合を始めている）
        let receiver = ChangeArrival()
        session.addChangeReceiver(receiver)

        contents.setFile("a.txt", "two\n", modificationSeconds: 50)
        host.emit([item("a.txt")])
        await clock.waitForSleepers()
        clock.advance(by: .milliseconds(100))
        await receiver.waitForChange()
        await session.documents.waitForPendingDiskChecks()

        #expect(document.textDocument?.buffer.string == "two\n")
        #expect(document.diskStatus == .present)
        session.close()
        await session.waitUntilClosed()
    }
}

/// 変化が届くまで待てる受け手
@MainActor
private final class ChangeArrival: WorkspaceChangeReceiving {
    private var arrived = false
    private var waiter: CheckedContinuation<Void, Never>?

    func workspaceDidChange(_ change: WorkspaceChange) {
        arrived = true
        waiter?.resume()
        waiter = nil
    }

    func waitForChange() async {
        guard !arrived else { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

/// 非アクティブ時の自動保存（ED-08。設計 2.5）
@MainActor
struct AutosaveTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    private func open(_ name: String, _ string: String, in documents: OpenDocuments) async throws -> (OpenDocument, FakeTextBuffer) {
        contents.setFile(name, string)
        let document = documents.open(path(name), presentation: .pinned)
        await documents.waitForPendingLoads()
        let buffer = try #require(document.textDocument?.buffer as? FakeTextBuffer)
        return (document, buffer)
    }

    /// 既定の方針は、非アクティブになったときに保存する（仕様 7.11）
    @Test func defaultPolicySavesWhenInactive() {
        #expect(AutosavePolicy.default.savesWhenInactive)
        #expect(AutosavePolicy.default.saves(on: .inactive))
        #expect(!AutosavePolicy(savesWhenInactive: false).saves(on: .inactive))
    }

    /// 未保存の文書がすべて保存される。衝突の文書とディスク上にない文書は保存しない
    @Test func autosaveSavesAllUnsavedDocumentsExceptDiskIssues() async throws {
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        let (a, aBuffer) = try await open("a.txt", "a\n", in: documents)
        let (b, bBuffer) = try await open("b.txt", "b\n", in: documents)
        let (clean, _) = try await open("clean.txt", "clean\n", in: documents)
        let (conflicted, conflictedBuffer) = try await open("conflict.txt", "c\n", in: documents)
        let (missing, missingBuffer) = try await open("missing.txt", "m\n", in: documents)
        for buffer in [aBuffer, bBuffer, conflictedBuffer, missingBuffer] {
            buffer.undoableReplace(0..<0, with: "X")
        }
        contents.setFile("conflict.txt", "agent\n", modificationSeconds: 50)
        contents.remove("missing.txt")
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("conflict.txt"), item("missing.txt")])))
        await documents.waitForPendingDiskChecks()

        let outcomes = await documents.autosave(on: .inactive, policy: .default)

        #expect(outcomes.map(\.document.path) == [a.path, b.path])
        #expect(outcomes.allSatisfy { $0.result == .saved })
        #expect(contents.data(at: "a.txt") == Data("Xa\n".utf8))
        #expect(contents.data(at: "b.txt") == Data("Xb\n".utf8))
        #expect(contents.data(at: "conflict.txt") == Data("agent\n".utf8))
        #expect(contents.data(at: "missing.txt") == nil)
        #expect(contents.writes.map(\.path) == [a.path, b.path])
        #expect(!a.hasUnsavedChanges && !b.hasUnsavedChanges && !clean.hasUnsavedChanges)
        #expect(conflicted.hasUnsavedChanges && missing.hasUnsavedChanges)
        #expect(conflicted.autosaveFailure == nil && missing.autosaveFailure == nil)
    }

    /// エージェントへ送る前の保存は、衝突とディスク上にない文書も対象にし、保存できなかったものを返す（設計 6.4。T62）
    @Test func savingBeforeAgentMessageReportsDiskIssues() async throws {
        #expect(AutosavePolicy.default.saves(on: .beforeAgentMessage))
        #expect(!AutosavePolicy(savesWhenInactive: true, savesBeforeAgentMessage: false).saves(on: .beforeAgentMessage))
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        let (a, aBuffer) = try await open("a.txt", "a\n", in: documents)
        let (conflicted, conflictedBuffer) = try await open("conflict.txt", "c\n", in: documents)
        let (missing, missingBuffer) = try await open("missing.txt", "m\n", in: documents)
        for buffer in [aBuffer, conflictedBuffer, missingBuffer] {
            buffer.undoableReplace(0..<0, with: "X")
        }
        contents.setFile("conflict.txt", "agent\n", modificationSeconds: 50)
        contents.remove("missing.txt")
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("conflict.txt"), item("missing.txt")])))
        await documents.waitForPendingDiskChecks()
        #expect(documents.unsavedDocumentPaths == [a.path, conflicted.path, missing.path])

        let failures = await documents.saveBeforeAgentMessage()

        #expect(failures == [
            TurnSaveFailure(path: conflicted.path, result: .conflict),
            TurnSaveFailure(path: missing.path, result: .missing),
        ])
        #expect(contents.data(at: "a.txt") == Data("Xa\n".utf8))
        #expect(contents.data(at: "conflict.txt") == Data("agent\n".utf8))
        #expect(documents.unsavedDocumentPaths == [conflicted.path, missing.path])
    }

    /// 方針が保存しないなら、何も書かない
    @Test func autosaveDoesNothingWhenDisabled() async throws {
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        let (document, buffer) = try await open("a.txt", "a\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")

        let outcomes = await documents.autosave(on: .inactive, policy: AutosavePolicy(savesWhenInactive: false))

        #expect(outcomes.isEmpty)
        #expect(contents.writes.isEmpty)
        #expect(document.hasUnsavedChanges)
    }

    /// 自動保存に失敗したら、文書は未保存のまま残り、失敗が文書に記録される（通知）。次に保存できたら消える
    @Test func failedAutosaveKeepsTheDocumentUnsavedAndIsReported() async throws {
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        let (document, buffer) = try await open("a.txt", "a\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        let error = WorkspaceError.permissionDenied(path("a.txt"))
        contents.setWriteFailure(error, for: "a.txt")

        let outcomes = await documents.autosave(on: .inactive, policy: .default)

        #expect(outcomes.map(\.result) == [.failed(error)])
        #expect(document.hasUnsavedChanges)
        let failure = try #require(document.autosaveFailure)
        #expect(failure.result == .failed(error))

        // 同じ理由で続けて失敗しても、新しい失敗として記録する
        _ = await documents.autosave(on: .inactive, policy: .default)
        #expect(document.autosaveFailure?.serial != failure.serial)

        contents.setWriteFailure(nil, for: "a.txt")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(document.autosaveFailure == nil)
    }

    /// 元のエンコーディングで表せない文字があれば、確かめずに書かず、失敗として記録する（計画 8 章 B7）
    @Test func autosaveDoesNotWriteUnrepresentableCharacters() async throws {
        let documents = OpenDocuments(content: contents, makeTextDocument: factory.make)
        contents.setFile("sjis.txt", bytes: [0x82, 0xA0, 0x0D, 0x0A])
        let document = documents.open(path("sjis.txt"), presentation: .pinned)
        await documents.waitForPendingLoads()
        let buffer = try #require(document.textDocument?.buffer as? FakeTextBuffer)
        buffer.undoableReplace(1..<1, with: "😀")

        let outcomes = await documents.autosave(on: .inactive, policy: .default)

        #expect(outcomes.map(\.result) == [.unrepresentableCharacters])
        #expect(contents.writes.isEmpty)
        #expect(document.hasUnsavedChanges)
        #expect(document.autosaveFailure?.result == .unrepresentableCharacters)
    }
}

/// 今の本文からディスクの本文への差（設計 2.5）
struct TextReplacementTests {
    @Test func identicalTextsHaveNoReplacement() {
        #expect(TextReplacement.between("abc", "abc") == nil)
        #expect(TextReplacement.between("", "") == nil)
    }

    @Test(arguments: [
        ("abc", "aXc", 1..<2, "X"),
        ("abc", "abXc", 2..<2, "X"),
        ("abc", "ac", 1..<2, ""),
        ("", "new", 0..<0, "new"),
        ("old", "", 0..<3, ""),
        ("aaa", "aaaa", 3..<3, "a"),
    ] as [(String, String, Range<Int>, String)])
    func replacementCoversOnlyTheDifference(old: String, new: String, range: Range<Int>, string: String) {
        #expect(TextReplacement.between(old, new) == TextReplacement(range: range, string: string))
    }

    /// 範囲の端でサロゲートの対を分けない
    @Test func replacementDoesNotSplitSurrogatePairs() throws {
        // 😀 = D83D DE00、😁 = D83D DE01。先頭の上位サロゲートが共通
        let replacement = try #require(TextReplacement.between("a😀b", "a😁b"))
        #expect(replacement == TextReplacement(range: 1..<3, string: "😁"))
        // 🙂 = D83D DE42、😂 = D83D DE02。末尾の下位サロゲートが共通にならない並び（念のため両方から確かめる）
        let suffixCase = try #require(TextReplacement.between("x\u{1F600}", "y\u{1F600}"))
        #expect(suffixCase == TextReplacement(range: 0..<1, string: "y"))
        // 下位サロゲートだけが共通（\u{10400} = D801 DC00、\u{1F400} = D83D DC00）
        let trail = try #require(TextReplacement.between("a\u{10400}", "a\u{1F400}"))
        #expect(trail == TextReplacement(range: 1..<3, string: "\u{1F400}"))
    }

    /// 置き換えを当てると新しい本文になる
    @Test func applyingTheReplacementYieldsTheNewText() throws {
        let pairs = [("one\ntwo\nthree\n", "one\nTWO\nthree\n"), ("日本語😀テキスト", "日本😀語テキスト"), ("a\r\nb", "a\nb")]
        for (old, new) in pairs {
            let replacement = try #require(TextReplacement.between(old, new))
            let result = NSMutableString(string: old)
            result.replaceCharacters(in: NSRange(replacement.range), with: replacement.string)
            #expect(result as String == new)
        }
    }
}
