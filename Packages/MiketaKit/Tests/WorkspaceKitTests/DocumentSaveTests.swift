import Foundation
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

/// 開いている文書の保存（設計 2.5、8.1。仕様 ED-01、ED-05、NFR-05）。
@MainActor
struct DocumentSaveTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    private func makeDocuments() -> OpenDocuments {
        OpenDocuments(content: contents, makeTextDocument: factory.make)
    }

    /// `bytes` のファイルを固定のタブで開き、読み終えるまで待つ
    private func open(_ name: String, bytes: [UInt8], in documents: OpenDocuments) async throws -> (OpenDocument, TextDocument, FakeTextBuffer) {
        contents.setFile(name, bytes: bytes)
        let document = documents.open(path(name), presentation: .pinned)
        await documents.waitForPendingLoads()
        let text = try #require(document.textDocument)
        let buffer = try #require(text.buffer as? FakeTextBuffer)
        return (document, text, buffer)
    }

    private func open(_ name: String, _ string: String, in documents: OpenDocuments) async throws -> (OpenDocument, TextDocument, FakeTextBuffer) {
        try await open(name, bytes: Array(string.utf8), in: documents)
    }

    /// 尋ねられたら `answer` を返し、尋ねられた内容を記録する
    @MainActor
    private final class UnrepresentablePrompt {
        var answer: Bool
        private(set) var asked: [(encoding: TextEncoding, ranges: [Range<Int>])] = []
        /// 尋ねられた時点で書かれていたか
        private(set) var writesWhenAsked: [Int] = []
        let contents: FakeFileContents

        init(answer: Bool, contents: FakeFileContents) {
            self.answer = answer
            self.contents = contents
        }

        var handling: UnrepresentableCharacterHandling {
            .ask { [self] characters in
                asked.append((characters.encoding, characters.ranges))
                writesWhenAsked.append(contents.writes.count)
                return answer
            }
        }
    }

    // MARK: - 書く内容

    /// 保存でエンコーディング、BOM、改行コード（混在を含む）が保たれ、編集した行だけが変わる
    @Test(arguments: [
        ("UTF-16LE、BOM、CRLF", [0xFF, 0xFE] + TextTestSupport.utf16LE("one\r\ntwo\r\n"), [0xFF, 0xFE] + TextTestSupport.utf16LE("Xone\r\ntwo\r\n")),
        ("UTF-8、BOM、混在", [0xEF, 0xBB, 0xBF] + Array("one\r\ntwo\nthree\r".utf8), [0xEF, 0xBB, 0xBF] + Array("Xone\r\ntwo\nthree\r".utf8)),
        ("Shift_JIS、混在", [0x82, 0xA0, 0x0D, 0x0A, 0x82, 0xA2, 0x0A], [0x58, 0x82, 0xA0, 0x0D, 0x0A, 0x82, 0xA2, 0x0A]),
        ("末尾の改行なし", Array("one\rtwo".utf8), Array("Xone\rtwo".utf8)),
    ] as [(String, [UInt8], [UInt8])])
    func savePreservesEncodingAndLineEndings(name: String, original: [UInt8], expected: [UInt8]) async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("file.txt", bytes: original, in: documents)
        let readStamp = try #require(contents.currentStamp(of: "file.txt"))
        buffer.undoableReplace(0..<0, with: "X")

        let result = await documents.save(document, unrepresentableCharacters: .doNotSave)

        #expect(result == .saved)
        #expect(contents.data(at: "file.txt").map(Array.init) == expected)
        #expect(contents.writes.map(\.precondition) == [.unchanged(readStamp)])
        #expect(!document.hasUnsavedChanges)
        #expect(!text.hasUnsavedChanges)
    }

    /// 保存の後に指紋が、書いた内容とホストが返したスタンプに更新される
    @Test func saveUpdatesTheFingerprint() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)

        let stamp = try #require(contents.currentStamp(of: "a.txt"))
        #expect(text.diskFingerprint == DiskFingerprint(contents: Data("Xone\n".utf8), stamp: stamp))
        // 次の保存は、書いた後のスタンプを前提にする
        buffer.undoableReplace(0..<0, with: "Y")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.writes.last?.precondition == .unchanged(stamp))
        #expect(contents.data(at: "a.txt") == Data("YXone\n".utf8))
    }

    /// 未保存の変更がなければ書かない
    @Test func documentWithoutChangesIsNotWritten() async throws {
        let documents = makeDocuments()
        let (document, _, _) = try await open("a.txt", "one\n", in: documents)

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.writes.isEmpty)
    }

    /// テキストでない文書（読み込み中、バイナリ）は書かない
    @Test func nonTextDocumentIsNotWritten() async throws {
        let documents = makeDocuments()
        contents.setFile("image.png", bytes: [0x89, 0x50, 0x4E, 0x47, 0x00, 0x00, 0x00, 0x0D])
        let image = documents.open(path("image.png"), presentation: .pinned)
        await documents.waitForPendingLoads()

        #expect(await documents.save(image, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.writes.isEmpty)
    }

    // MARK: - 失敗

    /// 書けなかったら未保存のまま残り、エラーが返る。指紋は変わらない
    @Test(arguments: [
        WorkspaceError.permissionDenied(WorkspacePath("a.txt")!),
        WorkspaceError.fileSystemFailed(WorkspacePath("a.txt")!, errno: ENOSPC),
    ])
    func failedWriteKeepsTheDocumentUnsaved(error: WorkspaceError) async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        let fingerprint = text.diskFingerprint
        buffer.undoableReplace(0..<0, with: "X")
        contents.setWriteFailure(error, for: "a.txt")

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .failed(error))
        #expect(document.hasUnsavedChanges)
        #expect(text.diskFingerprint == fingerprint)
        #expect(contents.data(at: "a.txt") == Data("one\n".utf8))

        // 直れば保存できる
        contents.setWriteFailure(nil, for: "a.txt")
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.data(at: "a.txt") == Data("Xone\n".utf8))
        #expect(!document.hasUnsavedChanges)
    }

    /// ディスクが最後に読んだときから変わっていたら、上書きせずに衝突を返す
    @Test func externalChangeIsNotOverwritten() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.setFile("a.txt", "changed by an agent\n", modificationSeconds: 50)

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .conflict)
        #expect(contents.data(at: "a.txt") == Data("changed by an agent\n".utf8))
        #expect(document.hasUnsavedChanges)
    }

    /// ファイルがなくなっていたら作り直さず、ないことを返す
    @Test func missingFileIsNotRecreated() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "X")
        contents.remove("a.txt")

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .missing)
        #expect(contents.data(at: "a.txt") == nil)
        #expect(document.hasUnsavedChanges)
    }

    // MARK: - 表せない文字（仕様 ED-05、計画 8 章 B7）

    private static let shiftJISBytes: [UInt8] = [0x82, 0xA0, 0x0D, 0x0A]   // あ CRLF

    /// 確かめない扱いでは書かずに返す
    @Test func unrepresentableCharactersAreNotWrittenWithoutAsking() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("sjis.txt", bytes: Self.shiftJISBytes, in: documents)
        buffer.undoableReplace(1..<1, with: "😀")

        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .unrepresentableCharacters)
        #expect(contents.writes.isEmpty)
        #expect(text.format.encoding == .shiftJIS)
        #expect(document.hasUnsavedChanges)
    }

    /// キャンセルが選ばれたら書かない。選ばれるまで書かない
    @Test func cancelledConfirmationDoesNotWrite() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("sjis.txt", bytes: Self.shiftJISBytes, in: documents)
        buffer.undoableReplace(1..<1, with: "😀")
        let prompt = UnrepresentablePrompt(answer: false, contents: contents)

        #expect(await documents.save(document, unrepresentableCharacters: prompt.handling) == .cancelled)
        #expect(prompt.asked.count == 1)
        #expect(prompt.asked.first?.encoding == .shiftJIS)
        #expect(prompt.asked.first?.ranges == [1..<3])
        #expect(contents.writes.isEmpty)
        #expect(text.format.encoding == .shiftJIS)
        #expect(document.hasUnsavedChanges)
    }

    /// 「UTF-8 で保存」では UTF-8 で書き、以後その文書は UTF-8 になる（次の保存は確かめない）
    @Test func saveAsUTF8WritesUTF8AndKeepsIt() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("sjis.txt", bytes: Self.shiftJISBytes, in: documents)
        buffer.undoableReplace(1..<1, with: "😀")
        let prompt = UnrepresentablePrompt(answer: true, contents: contents)

        #expect(await documents.save(document, unrepresentableCharacters: prompt.handling) == .saved)
        #expect(prompt.writesWhenAsked == [0])
        #expect(contents.data(at: "sjis.txt") == Data("あ😀\r\n".utf8))
        #expect(text.format == .utf8)
        #expect(!document.hasUnsavedChanges)

        buffer.undoableReplace(0..<0, with: "い")
        #expect(await documents.save(document, unrepresentableCharacters: prompt.handling) == .saved)
        #expect(prompt.asked.count == 1)
        #expect(contents.data(at: "sjis.txt") == Data("いあ😀\r\n".utf8))
    }

    /// 尋ねている間にタブが閉じられたら書かない
    @Test func closingWhileAskingDoesNotWrite() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("sjis.txt", bytes: Self.shiftJISBytes, in: documents)
        buffer.undoableReplace(1..<1, with: "😀")
        let handling = UnrepresentableCharacterHandling.ask { characters in
            documents.close(characters.document)
            return true
        }

        #expect(await documents.save(document, unrepresentableCharacters: handling) == .cancelled)
        #expect(contents.writes.isEmpty)
    }

    // MARK: - 保存の直列化と保存中の編集

    /// 保存の途中の編集は保たれ、未保存のまま残る。続けて求めた保存は前の保存を待ち、そのときの内容で書く
    @Test func savesOfADocumentRunOneAtATime() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "1")
        contents.holdWrites("a.txt")

        async let first = documents.save(document, unrepresentableCharacters: .doNotSave)
        await contents.waitUntilWriteHeld("a.txt")
        #expect(document.isSaving)
        // 保存の途中に編集し、もう一度保存を求める
        buffer.undoableReplace(1..<1, with: "2")
        async let second = documents.save(document, unrepresentableCharacters: .doNotSave)
        await Task.yield()
        #expect(contents.writes.isEmpty)
        contents.releaseWrites("a.txt")

        #expect(await first == .saved)
        #expect(await second == .saved)
        #expect(contents.writes.map { String(decoding: $0.data, as: UTF8.self) } == ["1one\n", "12one\n"])
        #expect(!document.hasUnsavedChanges)
        #expect(!document.isSaving)
    }

    /// 保存の途中の編集は、その保存が成功しても未保存のまま残る
    @Test func editDuringSaveStaysUnsaved() async throws {
        let documents = makeDocuments()
        let (document, text, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "1")
        contents.holdWrites("a.txt")

        async let result = documents.save(document, unrepresentableCharacters: .doNotSave)
        await contents.waitUntilWriteHeld("a.txt")
        buffer.undoableReplace(1..<1, with: "2")
        contents.releaseWrites("a.txt")

        #expect(await result == .saved)
        #expect(contents.data(at: "a.txt") == Data("1one\n".utf8))
        #expect(document.hasUnsavedChanges)
        // アンドゥで保存した内容に戻ると、未保存が消える
        text.undoManager.undo()
        #expect(!document.hasUnsavedChanges)
    }

    /// 保存を待つ文書を、すべての保存が終わるまで待てる
    @Test func waitingForPendingSaves() async throws {
        let documents = makeDocuments()
        let (document, _, buffer) = try await open("a.txt", "one\n", in: documents)
        buffer.undoableReplace(0..<0, with: "1")
        contents.holdWrites("a.txt")
        let save = Task { await documents.save(document, unrepresentableCharacters: .doNotSave) }
        await contents.waitUntilWriteHeld("a.txt")

        let waiter = Task { await documents.waitForPendingSaves(); return contents.writes.count }
        await Task.yield()
        contents.releaseWrites("a.txt")

        #expect(await waiter.value == 1)
        #expect(await save.value == .saved)
    }

    // MARK: - すべてを保存

    /// 未保存の文書だけを並び順に保存し、失敗しても残りを続ける
    @Test func saveAllSavesEveryUnsavedDocumentInOrder() async throws {
        let documents = makeDocuments()
        let (a, _, aBuffer) = try await open("a.txt", "a\n", in: documents)
        let (b, _, _) = try await open("b.txt", "b\n", in: documents)
        let (c, _, cBuffer) = try await open("c.txt", "c\n", in: documents)
        let (d, _, dBuffer) = try await open("d.txt", "d\n", in: documents)
        aBuffer.undoableReplace(0..<0, with: "1")
        cBuffer.undoableReplace(0..<0, with: "3")
        dBuffer.undoableReplace(0..<0, with: "4")
        contents.setWriteFailure(.permissionDenied(path("c.txt")), for: "c.txt")
        #expect(documents.documentsWithUnsavedChanges.map(\.name) == ["a.txt", "c.txt", "d.txt"])

        let outcomes = await documents.saveAll(unrepresentableCharacters: .doNotSave)

        #expect(outcomes.map(\.document.name) == ["a.txt", "c.txt", "d.txt"])
        #expect(outcomes.map(\.result) == [.saved, .failed(.permissionDenied(path("c.txt"))), .saved])
        #expect(contents.writes.map(\.path.description) == ["a.txt", "d.txt"])
        #expect(!a.hasUnsavedChanges && !b.hasUnsavedChanges && c.hasUnsavedChanges && !d.hasUnsavedChanges)
        #expect(documents.documentsWithUnsavedChanges.map(\.name) == ["c.txt"])
    }

    // MARK: - プレビューの置き換えの守り

    /// 未保存の変更があるプレビュータブは置き換えず、固定にして新しいプレビュータブを作る
    @Test func previewWithUnsavedChangesIsNotReplaced() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "a\n")
        contents.setFile("b.txt", "b\n")
        let a = documents.open(path("a.txt"), presentation: .preview)
        await documents.waitForPendingLoads()
        // 編集の知らせ（documentWasEdited）が届く前の変更
        a.textDocument?.buffer.replaceCharacters(in: 0..<0, with: "X")
        #expect(a.isPreview && a.hasUnsavedChanges)

        let b = documents.open(path("b.txt"), presentation: .preview)

        #expect(documents.documents.map(\.name) == ["a.txt", "b.txt"])
        #expect(!a.isPreview)
        #expect(b.isPreview)
        #expect(documents.selected === b)
        #expect(a.textDocument?.buffer.string == "Xa\n")
    }
}
