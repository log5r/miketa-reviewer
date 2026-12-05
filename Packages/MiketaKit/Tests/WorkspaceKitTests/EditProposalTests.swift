import AgentKit
import DiffCore
import Foundation
import Testing
import WorkspaceKit

private func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }
private func item(_ string: String) -> FileSystemEvent { FileSystemEvent(path: path(string), scope: .item) }

private func text(_ content: DiffTabContent?) -> TextDiff? {
    guard case .text(let diff) = content?.body else { return nil }
    return diff
}

// MARK: - 提案の内容

/// 編集の提案の前後の本文と差分（T68。設計 2.5 の「編集の提案のタブ」。仕様 AG-07）
struct EditProposalComputerTests {
    typealias Texts = EditProposalComputer.Texts

    private func texts(_ edit: FileEdit, disk: String?) -> Texts {
        EditProposalComputer.texts(of: edit, disk: disk)
    }

    /// Write は全文。ファイルがなければ旧側は空
    @Test func writeReplacesTheWholeFile() {
        let edit = FileEdit.write(path: "a.txt", content: "new\n")
        #expect(texts(edit, disk: "old\n") == Texts(old: "old\n", new: "new\n", isFragment: false))
        #expect(texts(edit, disk: nil) == Texts(old: "", new: "new\n", isFragment: false))
    }

    /// Edit は、置換の前の文字列がちょうど 1 か所にあれば、ディスクの本文に当てる
    @Test func editAppliesTheReplacementToTheDisk() {
        let edit = FileEdit.replace(path: "a.txt", oldString: "two", newString: "TWO", replaceAll: false)
        #expect(texts(edit, disk: "one\ntwo\nthree\n") == Texts(old: "one\ntwo\nthree\n", new: "one\nTWO\nthree\n", isFragment: false))
    }

    /// 全置換はすべてを置き換える
    @Test func replaceAllReplacesEveryOccurrence() {
        let edit = FileEdit.replace(path: "a.txt", oldString: "x", newString: "y", replaceAll: true)
        #expect(texts(edit, disk: "x1\nx2\n") == Texts(old: "x1\nx2\n", new: "y1\ny2\n", isFragment: false))
    }

    /// 置換の前の文字列が見つからないか、全置換でなく 2 か所以上にあれば、置換の前後の文字列同士を比べる
    @Test func missingOrAmbiguousOldStringComparesTheStringsThemselves() {
        let missing = FileEdit.replace(path: "a.txt", oldString: "zzz", newString: "ZZZ", replaceAll: false)
        #expect(texts(missing, disk: "one\n") == Texts(old: "zzz", new: "ZZZ", isFragment: true))
        let ambiguous = FileEdit.replace(path: "a.txt", oldString: "x", newString: "y", replaceAll: false)
        #expect(texts(ambiguous, disk: "x1\nx2\n") == Texts(old: "x", new: "y", isFragment: true))
        let replaceAllMissing = FileEdit.replace(path: "a.txt", oldString: "q", newString: "r", replaceAll: true)
        #expect(texts(replaceAllMissing, disk: "one\n").isFragment)
        // ファイルがない
        #expect(texts(missing, disk: nil) == Texts(old: "zzz", new: "ZZZ", isFragment: true))
    }

    /// 置換の前の文字列が空の Edit は、ファイルがないか空ならファイルを作る。中身があれば当てられない
    @Test func emptyOldStringCreatesAFile() {
        let edit = FileEdit.replace(path: "a.txt", oldString: "", newString: "hello\n", replaceAll: false)
        #expect(texts(edit, disk: nil) == Texts(old: "", new: "hello\n", isFragment: false))
        #expect(texts(edit, disk: "") == Texts(old: "", new: "hello\n", isFragment: false))
        #expect(texts(edit, disk: "x\n").isFragment)
    }

    /// Unicode の正規化で等しいだけの文字列は一致とみなさない（CLI と同じく文字の並びで探す）
    @Test func matchingIsLiteral() {
        let edit = FileEdit.replace(path: "a.txt", oldString: "cafe\u{301}", newString: "tea", replaceAll: false)
        #expect(texts(edit, disk: "caf\u{E9}\n").isFragment)
    }

    @Test func computedDiffComparesDiskWithTheProposal() async throws {
        let edit = FileEdit.replace(path: "a.txt", oldString: "two", newString: "TWO\nmore", replaceAll: false)
        let content = try await EditProposalComputer.compute(.init(disk: Data("one\ntwo\n".utf8), edit: edit))
        let diff = try #require(text(content))
        #expect(diff.oldLines == ["one", "two"])
        #expect(diff.newLines == ["one", "TWO", "more"])
        #expect(content.notes.isEmpty)
        #expect(EditProposalSummary(content) == EditProposalSummary(addedLines: 2, removedLines: 1))
    }

    /// 置換の前後だけを比べたときは注記を出す
    @Test func fragmentIsNoted() async throws {
        let edit = FileEdit.replace(path: "a.txt", oldString: "zzz", newString: "ZZZ", replaceAll: false)
        let content = try await EditProposalComputer.compute(.init(disk: Data("one\n".utf8), edit: edit))
        let diff = try #require(text(content))
        #expect(diff.oldLines == ["zzz"])
        #expect(diff.newLines == ["ZZZ"])
        #expect(content.notes == [.proposalFragment])
    }

    @Test func binaryOrIdenticalProposals() async throws {
        let binary = try await EditProposalComputer.compute(.init(disk: Data([0, 1, 2, 0]), edit: .write(path: "a", content: "x")))
        if case .binary = binary.body {} else { Issue.record("バイナリにならない: \(binary.body)") }
        #expect(EditProposalSummary(binary) == nil)
        let same = try await EditProposalComputer.compute(.init(disk: Data("a\n".utf8), edit: .write(path: "a", content: "a\n")))
        if case .identical = same.body {} else { Issue.record("変更なしにならない: \(same.body)") }
        #expect(EditProposalSummary(same) == EditProposalSummary(addedLines: 0, removedLines: 0))
    }

    /// 新しいファイルを書く提案は、全行が追加
    @Test func newFileIsAllAdded() async throws {
        let content = try await EditProposalComputer.compute(.init(disk: nil, edit: .write(path: "a", content: "a\nb\n")))
        #expect(EditProposalSummary(content) == EditProposalSummary(addedLines: 2, removedLines: 0))
    }
}

// MARK: - 提案と要求

struct EditProposalTests {
    let resolver = FileLocationResolver(rootURL: URL(filePath: "/Users/me/project", directoryHint: .isDirectory))

    private func request(_ content: [ToolCallContent]) -> PermissionRequest {
        PermissionRequest(
            id: PermissionRequestID("perm-1"),
            toolCall: ToolCall(id: ToolCallID("tool-1"), name: "Edit", kind: .edit, title: "a", content: content),
            options: [.allowOnce, .rejectOnce]
        )
    }

    /// 権限要求の提案のうち、ワークスペースの中のファイルだけを提案にする
    @Test func proposalsComeFromRequestsInTheWorkspace() {
        let edit = FileEdit.write(path: "/Users/me/project/src/a.swift", content: "x")
        let proposal = EditProposal(request([.edit(edit)]), resolver: resolver)
        #expect(proposal == EditProposal(requestID: PermissionRequestID("perm-1"), path: path("src/a.swift"), edit: edit))
        #expect(EditProposal(request([.edit(.write(path: "/etc/hosts", content: "x"))]), resolver: resolver) == nil)
        #expect(EditProposal(request([.text("ls")]), resolver: resolver) == nil)
    }

    /// 直した内容（M10）。Write は全文、Edit は置換の後の文字列を差し替える。直していなければ nil
    @Test func revisedEditsReplaceTheEditableText() {
        let write = EditProposal(requestID: PermissionRequestID("p"), path: path("a"), edit: .write(path: "/r/a", content: "old"))
        #expect(write.revisableText == "old")
        #expect(write.revised("old") == nil)
        #expect(write.revised("new") == .write(path: "/r/a", content: "new"))

        let replace = EditProposal(
            requestID: PermissionRequestID("p"), path: path("a"),
            edit: .replace(path: "/r/a", oldString: "x", newString: "y", replaceAll: true)
        )
        #expect(replace.revisableText == "y")
        #expect(replace.revised("z") == .replace(path: "/r/a", oldString: "x", newString: "z", replaceAll: true))
    }
}

// MARK: - タブ

/// 編集の提案のタブの開き方、計算し直し、閉じ方、保存（T68）
@MainActor
struct EditProposalTabTests {
    let contents = FakeFileContents()
    let factory = FakeTextDocumentFactory()

    private func makeDocuments() -> OpenDocuments {
        OpenDocuments(content: contents, makeTextDocument: factory.make)
    }

    private func proposal(_ id: String, _ name: String, _ edit: FileEdit) -> EditProposal {
        EditProposal(requestID: PermissionRequestID(id), path: path(name), edit: edit)
    }

    private func lines(_ document: OpenDocument) -> (old: [String], new: [String])? {
        text(document.diff?.loadedContent).map { ($0.oldLines, $0.newLines) }
    }

    /// 固定で開いて選び、ディスク（旧）と提案（新）を比べる。要求ごとに 1 つで、エディタのタブとは別
    @Test func opensPinnedAndComparesDiskWithProposal() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\ntwo\n")
        let editor = documents.open(path("a.txt"), presentation: .pinned)
        let first = proposal("perm-1", "a.txt", .replace(path: "a.txt", oldString: "two", newString: "TWO", replaceAll: false))

        let tab = documents.openProposal(first)
        await documents.waitForPendingDiskComparisons()

        #expect(tab.kind == .proposal)
        #expect(tab.proposal == first)
        #expect(tab.diff?.comparison == nil)
        #expect(!tab.isPreview)
        #expect(documents.selected === tab)
        #expect(documents.document(at: path("a.txt")) === editor)
        #expect(documents.proposalDocument(for: PermissionRequestID("perm-1")) === tab)
        #expect(lines(tab)?.old == ["one", "two"])
        #expect(lines(tab)?.new == ["one", "TWO"])

        documents.select(editor)
        #expect(documents.openProposal(first) === tab)
        #expect(documents.selected === tab)
        // 別の要求は別のタブ
        let second = documents.openProposal(proposal("perm-2", "a.txt", .write(path: "a.txt", content: "x\n")))
        #expect(second !== tab)
        #expect(documents.documents.count == 3)
    }

    /// 選択中なら、同じパスの作業ツリーの変化で計算し直す
    @Test func diskChangesRecomputeTheSelectedProposal() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\n")
        let tab = documents.openProposal(proposal("perm-1", "a.txt", .write(path: "a.txt", content: "new\n")))
        await documents.waitForPendingDiskComparisons()
        #expect(lines(tab)?.old == ["one"])

        contents.setFile("a.txt", "changed\n", modificationSeconds: 50)
        documents.workspaceDidChange(.workTree(WorkspaceChangeSet([item("a.txt")])))
        await documents.waitForPendingDiskComparisons()
        #expect(lines(tab)?.old == ["changed"])
    }

    /// 応答を待っていない要求のタブを閉じる
    @Test func resolvedProposalsAreClosed() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\n")
        let first = documents.openProposal(proposal("perm-1", "a.txt", .write(path: "a.txt", content: "1\n")))
        let second = documents.openProposal(proposal("perm-2", "a.txt", .write(path: "a.txt", content: "2\n")))

        documents.closeProposals(keeping: [PermissionRequestID("perm-2")])
        #expect(first.isClosed)
        #expect(!second.isClosed)
        documents.closeProposals(keeping: [])
        #expect(second.isClosed)
        #expect(documents.documents.isEmpty)
    }

    /// 保存しない。選択中なら選択中のタブを保存しない。名前変更・移動では付け替えない
    @Test func proposalsAreNeitherSavedNorRelocated() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\n")
        documents.open(path("a.txt"), presentation: .pinned)
        let tab = documents.openProposal(proposal("perm-1", "a.txt", .write(path: "a.txt", content: "x\n")))

        let state = documents.state
        #expect(state.tabs == [OpenDocumentTabState(path: path("a.txt"))])
        #expect(state.selectedPath == nil)

        contents.setFile("b.txt", "one\n")
        documents.relocate(for: PathMove(source: path("a.txt"), destination: path("b.txt")))
        #expect(tab.path == path("a.txt"))
        #expect(documents.document(at: path("b.txt")) != nil)
    }

    /// タブを開かずに計算する（行の要約）
    @Test func contentCanBeComputedWithoutATab() async throws {
        let documents = makeDocuments()
        contents.setFile("a.txt", "one\ntwo\n")
        let content = try await documents.editProposalContent(proposal("perm-1", "a.txt", .write(path: "a.txt", content: "one\n")))
        #expect(EditProposalSummary(content) == EditProposalSummary(addedLines: 0, removedLines: 1))
        #expect(documents.documents.isEmpty)
    }
}
