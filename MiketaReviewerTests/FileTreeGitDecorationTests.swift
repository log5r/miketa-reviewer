import AppKit
import Foundation
import GitKit
import Testing
import WorkspaceKit
@testable import MiketaReviewer

/// ファイルツリーの行の Git の状態（T41。設計書 2.5。仕様 FT-03、NFR-09）
@MainActor
struct FileTreeGitDecorationTests {
    private static let zero = ObjectID(hex: String(repeating: "0", count: 40))!
    private static let mapping = RepositoryPathMapping(
        workspaceRoot: URL(filePath: "/repo", directoryHint: .isDirectory),
        workTree: URL(filePath: "/repo", directoryHint: .isDirectory)
    )!

    private static func path(_ string: String) -> WorkspacePath { WorkspacePath(string)! }

    /// 状態ごとに文字と言葉があり、色だけに頼らない。無視は文字を出さず、名前を淡色にする
    @Test func everyStatusHasLetterAndWords() {
        for status in FileGitStatus.allCases {
            let decoration = FileTreeGitDecoration(status: status)
            #expect(decoration.accessibilityValue == FileTreeGitDecoration.name(of: status))
            if status == .ignored {
                #expect(decoration.badge == nil)
                #expect(decoration.dimsName)
                #expect(decoration.tint == nil)
            } else {
                #expect(decoration.badge?.isEmpty == false)
                #expect(!decoration.dimsName)
                #expect(decoration.tint != nil)
            }
        }
        #expect(Set(FileGitStatus.allCases.map(FileTreeGitDecoration.name(of:))).count == FileGitStatus.allCases.count)
        #expect(FileGitStatus.allCases.compactMap(FileTreeGitDecoration.letter(of:)) == ["M", "A", "D", "R", "C", "?", "U"])
    }

    /// 配下に変更があるフォルダは点と「変更を含む」。ファイルには付けない
    @Test func folderWithChangesShowsDot() {
        let map = FileGitStatusMap(
            status: RepositoryStatus(branch: BranchStatus(head: .branch("main"), commit: Self.zero), entries: [.untracked(RepoPath("Docs/new.md"))]),
            mapping: Self.mapping
        )

        let folder = FileTreeGitDecoration(map: map, path: Self.path("Docs"), isDirectory: true)
        #expect(folder.badge == "●")
        #expect(folder.accessibilityValue == FileTreeGitDecoration.containsChangesName)
        #expect(folder.tint == nil)
        #expect(FileTreeGitDecoration(map: map, path: Self.path("Docs/new.md"), isDirectory: false).badge == "?")
        #expect(FileTreeGitDecoration(map: map, path: Self.path("Other"), isDirectory: true) == .none)
        #expect(FileTreeGitDecoration.none.accessibilityValue == nil)
    }

    /// 状態のある行は、名前の要素のラベルが名前、値が状態の言葉。状態がなければ名前の文字がそのまま値
    @Test func cellExposesStatusAsAccessibilityValue() throws {
        let cell = FileTreeCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        cell.configure(name: "a.txt", icon: NSImage(), identifier: "a.txt", git: FileTreeGitDecoration(status: .modified))
        let element = try #require(cell.nameField.cell)
        #expect(element.accessibilityLabel() == "a.txt")
        #expect(element.accessibilityValue() as? String == FileTreeGitDecoration.name(of: .modified))
        #expect(element.accessibilityIdentifier() == "a.txt")

        cell.updateGitDecoration(.none)
        #expect(element.accessibilityLabel() == nil)
        #expect(element.accessibilityValue() as? String == "a.txt")
        #expect(cell.gitDecoration == .none)
    }

    /// 選択した行（強調の背景）では、名前を標準の色に戻す
    @Test func emphasizedRowUsesStandardColors() {
        let cell = FileTreeCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        cell.configure(name: "a.txt", icon: NSImage(), identifier: "a.txt", git: FileTreeGitDecoration(status: .deleted))
        #expect(cell.nameField.textColor == .systemRed)

        cell.backgroundStyle = .emphasized
        #expect(cell.nameField.textColor == .labelColor)
        cell.backgroundStyle = .normal
        #expect(cell.nameField.textColor == .systemRed)
    }
}
