import Foundation
@testable import MiketaReviewer
import Testing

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
}
