import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// エラーの文言（設計書 9 章）。アラートは出さず、文言だけを確かめる。
@MainActor
struct ErrorPresenterTests {
    @Test func cancellationIsNotPresented() {
        #expect(ErrorPresenter.content(for: CancellationError()) == nil)
    }

    @Test(arguments: [
        WorkspaceFolder.ResolutionError.notAFolder(URL(filePath: "/tmp/Notes.txt", directoryHint: .notDirectory)),
        WorkspaceFolder.ResolutionError.unreachable(URL(filePath: "/tmp/Missing Folder", directoryHint: .isDirectory)),
    ])
    func folderErrorNamesTheItem(error: WorkspaceFolder.ResolutionError) throws {
        let content = try #require(ErrorPresenter.content(for: error))
        let name: String = switch error {
        case .notAFolder(let url), .unreachable(let url), .notAFileURL(let url): url.lastPathComponent
        }
        #expect(content.message.contains(name))
        #expect(!content.informativeText.isEmpty)
    }

    @Test func notAFolderAndUnreachableAreExplainedDifferently() throws {
        let url = URL(filePath: "/tmp/Item", directoryHint: .notDirectory)
        let notAFolder = try #require(ErrorPresenter.content(for: WorkspaceFolder.ResolutionError.notAFolder(url)))
        let unreachable = try #require(ErrorPresenter.content(for: WorkspaceFolder.ResolutionError.unreachable(url)))
        #expect(notAFolder.message == unreachable.message)
        #expect(notAFolder.informativeText != unreachable.informativeText)
    }

    @Test func unknownErrorFallsBackToItsDescription() throws {
        let error = CocoaError(.fileReadNoPermission)
        let content = try #require(ErrorPresenter.content(for: error))
        #expect(content.informativeText == error.localizedDescription)
    }

    /// 自動保存の失敗（T13）は、名前と、保存の失敗のシートと同じ理由の文をバナーの 1 文にする
    @Test(arguments: [
        DocumentSaveResult.unrepresentableCharacters,
        .failed(.permissionDenied(WorkspacePath("a.txt")!)),
    ])
    func autosaveFailureMessageNamesTheFileAndTheReason(result: DocumentSaveResult) throws {
        let message = ErrorPresenter.autosaveFailureMessage(name: "a.txt", result: result)
        let sheet = try #require(ErrorPresenter.content(forSaving: "a.txt", result: result))
        let reason = try #require(sheet.informativeText.components(separatedBy: "\n\n").first)
        #expect(message.contains("a.txt"))
        #expect(message.hasSuffix(reason))
    }

    /// 「保存して作り直す」で元のフォルダがなかったとき（T13）は、ほかの書けなかった理由と分けて伝える
    @Test func recreateWithoutTheFolderIsExplained() throws {
        let missingFolder = try #require(ErrorPresenter.content(forSaving: "a.txt", result: .failed(.itemNotFound(WorkspacePath("dir/a.txt")!))))
        let other = try #require(ErrorPresenter.content(forSaving: "a.txt", result: .failed(.fileSystemFailed(WorkspacePath("a.txt")!, errno: EIO))))
        #expect(missingFolder.informativeText != other.informativeText)
    }
}
