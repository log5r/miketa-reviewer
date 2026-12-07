import AppKit
import Foundation
@testable import MiketaReviewer
import Testing
import WorkspaceKit

/// 答えを決めておく確認（本物のアラートを出さない）。尋ねられた内容を記録する
@MainActor
final class FakeUnsavedChangesPrompter: UnsavedChangesPrompting {
    enum Event: Equatable {
        case discardDrafts(Int)
        case saveChanges(String)
        case review(count: Int, reason: UnsavedChangesReviewReason, onWindow: Bool)
        case saveAsUTF8(String, TextEncoding)
        case failure(ErrorPresenter.Content)
        case sendWithUnsaved([String])
    }

    /// 文書 1 つの確認の答え（前から使う。尽きたらキャンセル）
    var saveChangesAnswers: [UnsavedChangesDecision] = []
    /// 2 つ以上のときの確認の答え（尽きたらキャンセル）
    var reviewAnswers: [UnsavedChangesReviewDecision] = []
    /// 表せない文字の確認の答え（尽きたらキャンセル）
    var saveAsUTF8Answers: [Bool] = []
    /// 文書 1 つの確認を尋ねられたときに呼ぶ（確認の間の変化を模す）
    var onAskToSaveChanges: (@MainActor (String) async -> Void)?
    private(set) var events: [Event] = []

    var discardDraftsAnswer = false

    func confirmDiscardDrafts(count: Int, on window: NSWindow) async -> Bool {
        events.append(.discardDrafts(count))
        return discardDraftsAnswer
    }

    var failures: [ErrorPresenter.Content] {
        events.compactMap { if case .failure(let content) = $0 { content } else { nil } }
    }

    func askToSaveChanges(documentName: String, on window: NSWindow) async -> UnsavedChangesDecision {
        events.append(.saveChanges(documentName))
        await onAskToSaveChanges?(documentName)
        return saveChangesAnswers.isEmpty ? .cancel : saveChangesAnswers.removeFirst()
    }

    func askToReviewChanges(count: Int, reason: UnsavedChangesReviewReason, on window: NSWindow?) async -> UnsavedChangesReviewDecision {
        events.append(.review(count: count, reason: reason, onWindow: window != nil))
        return reviewAnswers.isEmpty ? .cancel : reviewAnswers.removeFirst()
    }

    func askToSaveAsUTF8(documentName: String, encoding: TextEncoding, on window: NSWindow) async -> Bool {
        events.append(.saveAsUTF8(documentName, encoding))
        return saveAsUTF8Answers.isEmpty ? false : saveAsUTF8Answers.removeFirst()
    }

    func reportSaveFailure(_ content: ErrorPresenter.Content, on window: NSWindow) async {
        events.append(.failure(content))
    }

    /// 送る前の未保存の確認の答え（尽きたらキャンセル。T75）
    var sendAnswers: [UnsavedDocumentsChoice] = []

    func askToSendWithUnsavedChanges(fileNames: [String], on window: NSWindow) async -> UnsavedDocumentsChoice {
        events.append(.sendWithUnsaved(fileNames))
        return sendAnswers.isEmpty ? .cancel : sendAnswers.removeFirst()
    }
}

/// 一時フォルダのワークスペースのウィンドウ（画面には出さない）と、偽物の確認
@MainActor
final class SaveAndCloseFixture {
    let temporaryDirectory: URL
    let prompter = FakeUnsavedChangesPrompter()
    /// `presentWindow` に渡されたウィンドウ（前面に出そうとした順）
    private(set) var presented: [WorkspaceWindowController] = []
    private(set) lazy var manager = WorkspaceWindowManager(
        stateStorage: StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory)),
        trustPolicy: .assumeTrusted,
        settings: EditorTestSupport.makeSettings(),
        unsavedChangesPrompter: prompter
    ) { [unowned self] in presented.append($0) }

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "SaveAndCloseTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    /// `files`（相対パスと中身）を持つフォルダを作って開く
    func openWorkspace(_ name: String, files: [String: Data]) async throws -> WorkspaceWindowController {
        let folder = temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, data) in files {
            try EditorTabsFixture.write(data, to: path, in: folder)
        }
        return try await manager.openWorkspace(at: folder)
    }

    func openWorkspace(_ name: String, texts: [String: String]) async throws -> WorkspaceWindowController {
        try await openWorkspace(name, files: texts.mapValues { Data($0.utf8) })
    }

    /// 固定のタブで開き、読み終えるまで待つ
    @discardableResult
    func open(_ path: String, in controller: WorkspaceWindowController) async -> OpenDocument {
        let document = controller.session.documents.open(EditorTabsFixture.path(path), presentation: .pinned)
        await controller.session.documents.waitForPendingLoads()
        return document
    }

    /// 先頭に文字を入れて未保存にする
    func edit(_ document: OpenDocument, inserting text: String = "x") throws {
        let textDocument = try #require(document.textDocument)
        textDocument.buffer.replaceCharacters(in: 0..<0, with: text)
        #expect(document.hasUnsavedChanges)
    }

    func url(of path: String, in controller: WorkspaceWindowController) -> URL {
        controller.session.rootURL.appending(path: path, directoryHint: .notDirectory)
    }

    func diskText(of path: String, in controller: WorkspaceWindowController) throws -> String {
        try String(contentsOf: url(of: path, in: controller), encoding: .utf8)
    }

    /// ウィンドウを閉じ、状態の保存が終わるのを待ってから一時フォルダを消す
    func tearDown() async {
        for controller in manager.windowControllers {
            controller.window?.close()
        }
        await manager.saveAllWorkspaceStates()
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }
}
