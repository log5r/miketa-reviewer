import Foundation
import Testing
@testable import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

/// ファイル操作の入口とパスの付け替え（T14。設計 2.5 の「ファイル操作」、3.4。仕様 FT-02、ED-04、NFR-06）。
///
/// セッションは始めない（監視しない）。監視から届く変化は `workspaceDidChange(_:)` に直接渡す（時刻に依らない）。
@MainActor
struct FileOperationTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()
    let host: FakeWorkspaceHost
    let session: WorkspaceSession

    init() {
        host = FakeWorkspaceHost(fileContents: contents)
        session = WorkspaceSession(
            rootURL: URL(filePath: "/private/tmp/Example", directoryHint: .isDirectory),
            host: host, clock: ManualClock(), makeTextDocument: factory.make
        )
    }

    private var documents: OpenDocuments { session.documents }

    /// ファイルを一覧と内容の両方に置く
    private func addFile(_ name: String, _ text: String = "text\n") {
        host.addFile(name, size: Int64(text.utf8.count))
        contents.setFile(name, text)
    }

    /// 固定のタブで開き、読み終えるまで待つ
    private func open(_ name: String) async throws -> (OpenDocument, TextDocument) {
        let document = documents.open(path(name), presentation: .pinned)
        await documents.waitForPendingLoads()
        return (document, try #require(document.textDocument))
    }

    /// 監視の変化を渡し、照合が落ち着くまで待つ
    private func deliver(_ paths: String..., scope: ChangeScope = .item) async {
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet(paths.map { FileSystemEvent(path: path($0), scope: scope) })))
        await documents.waitForPendingDiskChecks()
    }

    // MARK: - 名前変更で開いているタブが追従する（ED-04）

    /// 同じタブ（`OpenDocument` と `TextDocument`）のまま新しいパスになり、未保存の変更とアンドゥの履歴が残る
    @Test func renamingKeepsTheTabUnsavedChangesAndUndo() async throws {
        addFile("a.txt", "one\n")
        let (document, text) = try await open("a.txt")
        try #require(text.buffer as? FakeTextBuffer).undoableReplace(0..<0, with: "X")

        let move = try await session.renameItem(at: path("a.txt"), to: "b.txt")
        await documents.waitForPendingDiskChecks()

        #expect(move == PathMove(source: path("a.txt"), destination: path("b.txt")))
        #expect(host.operations == [.move(path("a.txt"), path("b.txt"))])
        #expect(documents.documents.count == 1)
        #expect(document.path == path("b.txt"))
        #expect(document.textDocument === text)
        #expect(document.hasUnsavedChanges)
        #expect(text.undoManager.canUndo)
        #expect(document.diskStatus == .present)
        #expect(documents.document(at: path("b.txt")) === document)
        #expect(documents.state.tabs.map(\.path) == [path("b.txt")])
        // 保存は新しいパスに書く
        #expect(await documents.save(document, unrepresentableCharacters: .doNotSave) == .saved)
        #expect(contents.writes.map(\.path) == [path("b.txt")])
    }

    /// フォルダの名前変更では、配下のタブがすべて追従する。ほかのタブと展開状態は変わらない
    @Test func renamingAFolderRelocatesEveryTabUnderIt() async throws {
        host.addDirectory("src")
        host.addDirectory("src/core")
        addFile("src/a.swift")
        addFile("src/core/b.swift")
        addFile("srcx.swift")
        host.addDirectory("other")
        let (a, _) = try await open("src/a.swift")
        let (b, _) = try await open("src/core/b.swift")
        let (other, _) = try await open("srcx.swift")
        session.fileTree.restoreExpandedPaths([path("src"), path("src/core"), path("other")])

        try await session.renameItem(at: path("src"), to: "Sources")
        await documents.waitForPendingDiskChecks()

        #expect(a.path == path("Sources/a.swift"))
        #expect(b.path == path("Sources/core/b.swift"))
        #expect(other.path == path("srcx.swift"))
        #expect([a, b, other].allSatisfy { $0.diskStatus == .present })
        #expect(session.fileTree.expandedPaths == [path("Sources"), path("Sources/core"), path("other")])
    }

    /// 大文字小文字だけの変更（大文字小文字を区別しないボリューム）
    @Test func caseOnlyRenameFollows() async throws {
        addFile("readme.md")
        let (document, _) = try await open("readme.md")

        try await session.renameItem(at: path("readme.md"), to: "README.md")

        #expect(document.path == path("README.md"))
        #expect(host.operations == [.move(path("readme.md"), path("README.md"))])
    }

    /// 元のパスの変化が先に届いて「ディスク上にない」になっていても、付け替えた後の照合で戻る
    @Test func missingStateFromTheOldPathIsClearedAfterRelocation() async throws {
        addFile("a.txt")
        let (document, _) = try await open("a.txt")
        // ホストで動かし、付け替える前に元のパスの変化が届いた
        _ = try await host.moveItem(at: path("a.txt"), to: path("b.txt"))
        await deliver("a.txt")
        #expect(document.diskStatus == .missing)

        documents.relocate(for: PathMove(source: path("a.txt"), destination: path("b.txt")))
        await documents.waitForPendingDiskChecks()

        #expect(document.path == path("b.txt"))
        #expect(document.diskStatus == .present)
    }

    /// 動かす前に、対象の文書の進行中の保存を待つ（保存が元のパスに書き終えてから動かす）
    @Test func renameWaitsForPendingSaves() async throws {
        addFile("a.txt", "one\n")
        let (document, text) = try await open("a.txt")
        text.buffer.replaceCharacters(in: 0..<0, with: "X")
        contents.holdWrites("a.txt")
        let save = Task { await documents.save(document, unrepresentableCharacters: .doNotSave) }
        await contents.waitUntilWriteHeld("a.txt")

        let rename = Task { try await session.renameItem(at: path("a.txt"), to: "b.txt") }
        await Task.yield()
        #expect(host.operations.isEmpty)
        contents.releaseWrites("a.txt")

        #expect(await save.value == .saved)
        _ = try await rename.value
        await documents.waitForPendingDiskChecks()
        #expect(contents.writes.map(\.path) == [path("a.txt")])
        #expect(String(decoding: try #require(contents.data(at: "b.txt")), as: UTF8.self) == "Xone\n")
        #expect(document.path == path("b.txt"))
        #expect(!document.hasUnsavedChanges)
        #expect(document.diskStatus == .present)
    }

    /// 読み込み中の文書は、新しいパスで読み直す
    @Test func loadingDocumentIsReadFromTheNewPath() async throws {
        addFile("a.txt", "one\n")
        contents.hold("a.txt")
        let document = documents.open(path("a.txt"), presentation: .pinned)
        await contents.waitUntilHeld("a.txt")

        try await session.renameItem(at: path("a.txt"), to: "b.txt")
        contents.release("a.txt")
        await documents.waitForPendingLoads()

        #expect(document.path == path("b.txt"))
        #expect(document.textDocument?.buffer.string == "one\n")
    }

    /// 移動先を開いていた古いタブ（ディスク上にない）は閉じ、同じパスのタブを 2 つにしない
    @Test func staleTabAtTheDestinationIsClosed() async throws {
        addFile("a.txt", "a\n")
        addFile("b.txt", "b\n")
        let (a, _) = try await open("a.txt")
        let (b, _) = try await open("b.txt")
        host.remove("b.txt")
        contents.remove("b.txt")
        await deliver("b.txt")
        #expect(b.diskStatus == .missing)

        try await session.renameItem(at: path("a.txt"), to: "b.txt")

        #expect(documents.documents.count == 1 && documents.documents.first === a)
        #expect(b.isClosed)
        #expect(a.path == path("b.txt"))
    }

    /// 移動先を開いている古いタブに未保存の変更があれば、ディスクに触れずに断る
    @Test func unsavedTabAtTheDestinationBlocksTheMove() async throws {
        addFile("a.txt", "a\n")
        addFile("b.txt", "b\n")
        _ = try await open("a.txt")
        let (b, bText) = try await open("b.txt")
        bText.buffer.replaceCharacters(in: 0..<0, with: "X")
        host.remove("b.txt")
        contents.remove("b.txt")

        await #expect(throws: WorkspaceError.itemExists(path("b.txt"))) {
            try await session.renameItem(at: path("a.txt"), to: "b.txt")
        }
        #expect(host.operations.isEmpty)
        #expect(b.path == path("b.txt"))
        #expect(!b.isClosed)
    }

    // MARK: - 名前の検証

    @Test func invalidNamesAreRejectedWithoutTouchingTheDisk() async throws {
        addFile("a.txt")
        addFile("B.txt")
        host.addFile(".DS_Store")
        for (name, problem) in [("", FileNameProblem.empty), ("x/y", .invalidCharacter), ("..", .reserved),
                                ("b.txt", .alreadyExists("B.txt")), (".ds_store", .alreadyExists(".DS_Store"))] {
            await #expect(throws: WorkspaceError.invalidName(problem)) {
                try await session.renameItem(at: path("a.txt"), to: name)
            }
        }
        #expect(host.operations.isEmpty)
        // 同じ名前は何もしない
        #expect(try await session.renameItem(at: path("a.txt"), to: "a.txt") == nil)
        #expect(host.operations.isEmpty)
        // 大文字小文字を区別するボリュームでは別の名前
        host.namesAreCaseSensitive = true
        #expect(try await session.renameItem(at: path("a.txt"), to: "b.txt") != nil)
    }

    /// 検証の後に同じ名前が作られたら、ホストの itemExists がそのまま返る
    @Test func collisionAfterValidationIsReportedByTheHost() async throws {
        addFile("a.txt")
        host.beforeNextOperation { [host] in host.addFile("b.txt") }

        await #expect(throws: WorkspaceError.itemExists(path("b.txt"))) {
            try await session.renameItem(at: path("a.txt"), to: "b.txt")
        }
    }

    // MARK: - 新規作成と複製

    @Test func createsItemsWithAvailableNames() async throws {
        host.addDirectory("src")
        host.addDirectory("src/untitled folder")

        let file = try await session.createFile(preferredName: "untitled file", in: path("src"))
        let folder = try await session.createDirectory(preferredName: "untitled folder", in: path("src"))
        let second = try await session.createFile(preferredName: "untitled file", in: path("src"))

        #expect(file == path("src/untitled file"))
        #expect(folder == path("src/untitled folder 2"))
        #expect(second == path("src/untitled file 2"))
        #expect(contents.writes.map(\.precondition) == [.absent, .absent])
        #expect(contents.data(at: "src/untitled file") == Data())
        #expect(host.operations == [.createDirectory(path("src/untitled folder 2"))])
    }

    /// 検証の後に同じ名前が作られたら、名前を決め直す
    @Test func creationRetriesWhenTheNameIsTakenMeanwhile() async throws {
        host.beforeNextOperation { [host] in host.addDirectory("untitled folder") }

        let folder = try await session.createDirectory(preferredName: "untitled folder", in: .root)

        #expect(folder == path("untitled folder 2"))
    }

    @Test func duplicatesNextToTheOriginal() async throws {
        host.addDirectory("src")
        addFile("src/a.txt", "a\n")
        host.addDirectory("lib")

        let copy = try await session.duplicateItem(at: path("src/a.txt"), copyWord: "copy")
        let again = try await session.duplicateItem(at: path("src/a.txt"), copyWord: "copy")
        let folder = try await session.duplicateItem(at: path("lib"), copyWord: "のコピー")

        #expect(copy == path("src/a copy.txt"))
        #expect(again == path("src/a copy 2.txt"))
        #expect(folder == path("lib のコピー"))
        #expect(contents.data(at: "src/a copy.txt") == Data("a\n".utf8))
        await #expect(throws: WorkspaceError.itemNotFound(path("missing.txt"))) {
            try await session.duplicateItem(at: path("missing.txt"), copyWord: "copy")
        }
    }

    // MARK: - ゴミ箱と確認の条件（NFR-06）

    /// 確認が要るのは、対象（配下を含む）に未保存の変更がある開いている文書が含まれるときだけ
    @Test func confirmationIsNeededOnlyForUnsavedOpenDocuments() async throws {
        host.addDirectory("src")
        addFile("src/a.txt")
        addFile("src/b.txt")
        addFile("c.txt")
        addFile("srcx.txt")
        let (a, aText) = try await open("src/a.txt")
        _ = try await open("src/b.txt")
        let (_, cText) = try await open("c.txt")
        let (_, xText) = try await open("srcx.txt")
        cText.buffer.replaceCharacters(in: 0..<0, with: "X")
        xText.buffer.replaceCharacters(in: 0..<0, with: "X")

        // 開いているが未保存でない、開いていない、関係のない場所だけが未保存
        #expect(await session.unsavedDocuments(affectedBy: [path("src")]).isEmpty)
        #expect(await session.unsavedDocuments(affectedBy: [path("src/b.txt")]).isEmpty)
        aText.buffer.replaceCharacters(in: 0..<0, with: "X")
        let unsaved = await session.unsavedDocuments(affectedBy: [path("src")])
        #expect(unsaved.count == 1 && unsaved.first === a)
        #expect(await session.unsavedDocuments(affectedBy: [path("src/a.txt"), path("c.txt")]).count == 2)
        #expect(documents.documents(affectedBy: [path("src")]).count == 2)
    }

    /// 保存の途中の文書は、保存を待ってから数える（保存の直後の削除で確認を出さない）
    @Test func confirmationWaitsForPendingSaves() async throws {
        addFile("a.txt")
        let (document, text) = try await open("a.txt")
        text.buffer.replaceCharacters(in: 0..<0, with: "X")
        contents.holdWrites("a.txt")
        let save = Task { await documents.save(document, unrepresentableCharacters: .doNotSave) }
        await contents.waitUntilWriteHeld("a.txt")

        let check = Task { await session.unsavedDocuments(affectedBy: [path("a.txt")]) }
        await Task.yield()
        contents.releaseWrites("a.txt")

        #expect(await save.value == .saved)
        #expect(await check.value.isEmpty)
    }

    /// ゴミ箱に移したファイルの開いているタブは、監視の経路で「ディスク上にない」状態になる（T13）。タブは閉じない
    @Test func trashedFileTabBecomesMissing() async throws {
        host.addDirectory("src")
        addFile("src/a.txt")
        let (document, _) = try await open("src/a.txt")

        try await session.trashItem(at: path("src"))
        #expect(host.operations == [.trash(path("src"))])
        #expect(document.diskStatus == .present)
        // フォルダの削除は、監視から配下ごとの変化（.subtree）として届く（設計 3.5）
        await deliver("src", scope: .subtree)

        #expect(document.diskStatus == .missing)
        #expect(!document.isClosed)
        #expect(document.path == path("src/a.txt"))
    }

    @Test func trashFailuresArePassedThrough() async throws {
        addFile("a.txt")
        host.setOperationFailure(.trashUnavailable(path("a.txt")), for: "a.txt")

        await #expect(throws: WorkspaceError.trashUnavailable(path("a.txt"))) {
            try await session.trashItem(at: path("a.txt"))
        }
    }

    // MARK: - 移動とコピー（T15。仕様 FT-02、ED-04）

    /// フォルダを別のフォルダへ移すと、配下のタブがすべて追従する。未保存の変更とアンドゥの履歴は同じ文書のまま残る
    @Test func movingAFolderIntoAnotherKeepsItsTabsUnsavedChangesAndUndo() async throws {
        host.addDirectory("src")
        host.addDirectory("src/core")
        addFile("src/a.swift", "a\n")
        addFile("src/core/b.swift", "b\n")
        host.addDirectory("lib")
        let (a, aText) = try await open("src/a.swift")
        let (b, _) = try await open("src/core/b.swift")
        try #require(aText.buffer as? FakeTextBuffer).undoableReplace(0..<0, with: "X")
        session.fileTree.restoreExpandedPaths([path("src"), path("src/core")])

        let move = try await session.moveItem(at: path("src"), into: path("lib"))
        await documents.waitForPendingDiskChecks()

        #expect(move == PathMove(source: path("src"), destination: path("lib/src")))
        #expect(host.operations == [.move(path("src"), path("lib/src"))])
        #expect(a.path == path("lib/src/a.swift"))
        #expect(b.path == path("lib/src/core/b.swift"))
        #expect(a.textDocument === aText)
        #expect(a.hasUnsavedChanges)
        #expect(aText.undoManager.canUndo)
        #expect([a, b].allSatisfy { $0.diskStatus == .present })
        #expect(session.fileTree.expandedPaths == [path("lib/src"), path("lib/src/core")])
    }

    /// 同じ場所への移動は何もしない。移動先に同じ名前があれば、上書きせずに itemExists（大文字小文字違いも）
    @Test func movingIntoAFolderDoesNotOverwrite() async throws {
        addFile("a.txt")
        host.addDirectory("lib")
        addFile("lib/A.txt")

        #expect(try await session.moveItem(at: path("a.txt"), into: .root) == nil)
        await #expect(throws: WorkspaceError.itemExists(path("lib/a.txt"))) {
            try await session.moveItem(at: path("a.txt"), into: path("lib"))
        }
        #expect(host.operations.isEmpty)
    }

    /// 自分自身と配下へは、ディスクに触れずに断る
    @Test func movingOrCopyingIntoItselfIsRejected() async throws {
        host.addDirectory("src")
        host.addDirectory("src/core")

        await #expect(throws: WorkspaceError.fileSystemFailed(path("src/core"), errno: EINVAL)) {
            try await session.moveItem(at: path("src"), into: path("src/core"))
        }
        await #expect(throws: WorkspaceError.fileSystemFailed(path("src"), errno: EINVAL)) {
            try await session.copyItem(at: path("src"), into: path("src"), copyWord: "copy")
        }
        #expect(host.operations.isEmpty)
    }

    /// 移動先を開いている古いタブに未保存の変更があれば、別のフォルダへの移動も断る（T14 と同じ）
    @Test func unsavedTabAtTheDestinationBlocksTheMoveIntoAFolder() async throws {
        addFile("a.txt", "a\n")
        host.addDirectory("lib")
        addFile("lib/a.txt", "old\n")
        let (stale, staleText) = try await open("lib/a.txt")
        staleText.buffer.replaceCharacters(in: 0..<0, with: "X")
        host.remove("lib/a.txt")
        contents.remove("lib/a.txt")

        await #expect(throws: WorkspaceError.itemExists(path("lib/a.txt"))) {
            try await session.moveItem(at: path("a.txt"), into: path("lib"))
        }
        #expect(host.operations.isEmpty)
        #expect(!stale.isClosed)
    }

    /// コピーは、同じ名前がなければ同じ名前、あれば複製と同じ名前の付け方（上書きしない）
    @Test func copyingIntoAFolderNamesLikeADuplicateOnlyWhenTaken() async throws {
        host.addDirectory("src")
        addFile("src/a.txt", "a\n")
        host.addDirectory("lib")
        addFile("lib/A.txt", "other\n")
        host.addDirectory("docs")

        let plain = try await session.copyItem(at: path("src/a.txt"), into: path("docs"), copyWord: "copy")
        let taken = try await session.copyItem(at: path("src/a.txt"), into: path("lib"), copyWord: "copy")
        let same = try await session.copyItem(at: path("src/a.txt"), into: path("src"), copyWord: "copy")
        let folder = try await session.copyItem(at: path("src"), into: path("lib"), copyWord: "のコピー")

        #expect(plain == path("docs/a.txt"))
        #expect(taken == path("lib/a copy.txt"))
        #expect(same == path("src/a copy.txt"))
        #expect(folder == path("lib/src"))
        #expect(contents.data(at: "lib/a copy.txt") == Data("a\n".utf8))
        #expect(contents.data(at: "lib/A.txt") == Data("other\n".utf8))
        await #expect(throws: WorkspaceError.itemNotFound(path("missing.txt"))) {
            try await session.copyItem(at: path("missing.txt"), into: path("lib"), copyWord: "copy")
        }
    }

    /// 検証の後に同じ名前が作られたら、名前を決め直す
    @Test func copyRetriesWhenTheNameIsTakenMeanwhile() async throws {
        addFile("a.txt")
        host.addDirectory("lib")
        host.beforeNextOperation { [host] in host.addFile("lib/a.txt") }

        let copy = try await session.copyItem(at: path("a.txt"), into: path("lib"), copyWord: "copy")

        #expect(copy == path("lib/a copy.txt"))
    }
}
