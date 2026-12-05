import AppKit
import Foundation
import GitCLI
import GitKit
import LocalHost
import ProcessKit
import Testing
import WorkspaceKit
@testable import MiketaReviewer

/// 進行中の操作のバナー（T49。設計書 2.3 の「進行中の操作のバナー」。仕様 GIT-09、NFR-09）。
///
/// 続行・中止・スキップの可否と、最中にほかの操作を止めることは `WorkspaceKit` の `RemoteOperationsTests` で確かめる。
/// ここでは、状態からバナーの文言とボタンの有効・無効、メニュー、中止の確認、失敗の文言、ウィンドウの中の位置を確かめる
@MainActor
final class OperationBannerTests {
    private let temporaryDirectory: URL
    private var controllers: [WorkspaceWindowController] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "OperationBannerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    /// 可否を決めた閉包（`RemoteOperations.blocker(for:)` の代わり）
    private static func blocker(
        _ operation: InProgressOperation, conflicts: Int, busy: Bool = false
    ) -> (OperationAction) -> OperationControlBlocker? {
        { action in
            guard operation.supportedActions.contains(action) else { return .unavailable }
            if busy { return .busy }
            return action == .continue && conflicts > 0 ? .unresolvedConflicts : nil
        }
    }

    private static func content(
        _ operation: InProgressOperation, conflicts: Int, busy: Bool = false, canCommit: Bool = true
    ) throws -> OperationBannerContent {
        try #require(OperationBannerContent.make(
            status: InProgressOperationStatus(operation: operation, conflictCount: conflicts),
            blocker: blocker(operation, conflicts: conflicts, busy: busy),
            canCommit: canCommit
        ))
    }

    // MARK: - 中身

    /// 進行中の操作がなければバナーを出さない
    @Test func noBannerWithoutOperation() {
        #expect(OperationBannerContent.make(status: nil, blocker: { _ in nil }, canCommit: true) == nil)
    }

    /// リベース、チェリーピック、revert は「続行」「スキップ」「中止…」。競合が残っていると続行だけができず、理由をヘルプタグに出す
    @Test func sequencerOperationsOfferThreeButtons() throws {
        for operation in [InProgressOperation.rebase, .cherryPick, .revert] {
            let content = try Self.content(operation, conflicts: 2)
            #expect(content.buttons.map(\.command) == [.continue, .skip, .abort])
            #expect(content.buttons.map(\.title) == [
                OperationBannerPresentation.buttonTitle(.continue),
                OperationBannerPresentation.buttonTitle(.skip),
                OperationBannerPresentation.buttonTitle(.abort),
            ])
            #expect(content.buttons.map(\.isEnabled) == [false, true, true])
            #expect(content.buttons[0].help == OperationBannerPresentation.reason(.unresolvedConflicts))
            #expect(content.hasConflicts)

            let resolved = try Self.content(operation, conflicts: 0)
            #expect(resolved.buttons.allSatisfy { $0.isEnabled })
            #expect(resolved.buttons[0].help == OperationBannerPresentation.help(.continue, operation: operation))
            #expect(!resolved.hasConflicts)
        }
    }

    /// マージは「マージをコミット…」と「中止…」。スキップはない。競合が残っている、コミットできないときはコミットへ移れない（K12）
    @Test func mergeOffersCommitAndAbort() throws {
        let content = try Self.content(.merge, conflicts: 1)
        #expect(content.buttons.map(\.command) == [.continue, .abort])
        #expect(content.buttons[0].title == OperationBannerPresentation.commitMerge)
        #expect(content.buttons.map(\.isEnabled) == [false, true])
        #expect(content.buttons[0].help == OperationBannerPresentation.reason(.unresolvedConflicts))

        #expect(try Self.content(.merge, conflicts: 0).buttons.map(\.isEnabled) == [true, true])
        let busy = try Self.content(.merge, conflicts: 0, busy: true, canCommit: false)
        #expect(busy.buttons.map(\.isEnabled) == [false, false])
        #expect(busy.buttons.allSatisfy { $0.help == OperationBannerPresentation.reason(.busy) })
    }

    /// ほかの操作の最中は、どのボタンも押せない
    @Test func busyDisablesAllButtons() throws {
        let content = try Self.content(.rebase, conflicts: 0, busy: true)
        #expect(content.buttons.allSatisfy { !$0.isEnabled && $0.help == OperationBannerPresentation.reason(.busy) })
    }

    /// 本文は操作の種類と、競合の数か次にすること
    @Test func messageNamesOperationAndConflicts() {
        let rebase = OperationBannerPresentation.message(for: InProgressOperationStatus(operation: .rebase, conflictCount: 3))
        #expect(rebase.hasPrefix(OperationBannerPresentation.inProgressTitle(.rebase)))
        #expect(rebase.contains("3"))
        let merge = OperationBannerPresentation.message(for: InProgressOperationStatus(operation: .merge, conflictCount: 0))
        #expect(merge.hasPrefix(OperationBannerPresentation.inProgressTitle(.merge)))
        #expect(merge != OperationBannerPresentation.message(for: InProgressOperationStatus(operation: .cherryPick, conflictCount: 0)))
        let titles = InProgressOperation.allCases.map(OperationBannerPresentation.inProgressTitle)
        #expect(Set(titles).count == titles.count)
    }

    // MARK: - バナーのビュー

    /// 中身を当てるとボタンと識別子が付き、外すと畳む。同じ中身では作り直さない。本文が変わったときだけ知らせる
    @Test func bannerAppliesContent() throws {
        let banner = OperationBannerViewController()
        banner.loadViewIfNeeded()
        #expect(banner.isHidden)

        let content = try Self.content(.rebase, conflicts: 1)
        #expect(banner.apply(content))
        #expect(!banner.isHidden)
        let view = try #require(banner.bannerView)
        #expect(view.kind == .inProgressOperation)
        #expect(view.accessibilityIdentifier() == EditorBannerKind.inProgressOperation.accessibilityIdentifier)
        #expect(view.messageField.stringValue == content.message)
        #expect(!view.isClosable)
        #expect(view.actionButtons.map(\.title) == content.buttons.map(\.title))
        #expect(view.actionButtons.map(\.isEnabled) == [false, true, true])
        #expect(view.actionButtons.map { $0.accessibilityIdentifier() } == content.buttons.map(\.command.accessibilityIdentifier))
        #expect(view.actionButtons[0].toolTip == OperationBannerPresentation.reason(.unresolvedConflicts))

        #expect(!banner.apply(content))
        #expect(banner.bannerView === view)

        // 競合を解いた（本文が変わる）
        #expect(banner.apply(try Self.content(.rebase, conflicts: 0)))
        // 最中になった（本文は同じ）
        #expect(!banner.apply(try Self.content(.rebase, conflicts: 0, busy: true)))
        #expect(banner.bannerView?.actionButtons.allSatisfy { !$0.isEnabled } == true)

        #expect(!banner.apply(nil))
        #expect(banner.isHidden)
        #expect(banner.bannerView == nil)
    }

    /// ボタンを押すと、そのコマンドを知らせる
    @Test func bannerButtonsSendCommands() throws {
        let banner = OperationBannerViewController()
        banner.loadViewIfNeeded()
        var received: [OperationBannerContent.Command] = []
        banner.onCommand = { received.append($0) }
        banner.apply(try Self.content(.cherryPick, conflicts: 0))

        for command in OperationBannerContent.Command.allCases {
            try #require(banner.button(for: command)).performClick(nil)
        }
        #expect(received == [.continue, .skip, .abort])
    }

    // MARK: - ウィンドウ

    private func makeWindowController() throws -> WorkspaceWindowController {
        let folder = try WorkspaceFolder(resolving: temporaryDirectory)
        let session = WorkspaceSession(rootURL: folder.url, host: try LocalWorkspaceHost(folder: folder.url))
        let storage = StateStorage(rootURL: temporaryDirectory.appending(path: "State", directoryHint: .isDirectory))
        let controller = WorkspaceWindowController(
            session: session, folderIdentity: folder.identity,
            stateKeeper: WorkspaceStateKeeper(storage: storage, workspaceID: folder.workspaceID),
            trustPolicy: .assumeTrusted,
            settings: EditorTestSupport.makeSettings()
        )
        controllers.append(controller)
        return controller
    }

    /// バナーは中央の領域の上端の付属で、タブバー（中央の領域の安全な範囲）の上に出る。畳むと高さを取らない
    @Test func bannerSitsAboveEditorArea() throws {
        let controller = try makeWindowController()
        defer { controller.window?.close() }
        let window = try #require(controller.window)
        let split = controller.splitViewController
        #expect(split.editorAreaItem.topAlignedAccessoryViewControllers.contains { $0 === split.operationBanner })

        window.layoutIfNeeded()
        let editorArea = split.editorAreaViewController.view
        let insetWithoutBanner = editorArea.safeAreaInsets.top

        split.operationBanner.apply(try Self.content(.rebase, conflicts: 1))
        window.layoutIfNeeded()
        let banner = try #require(split.operationBanner.bannerView)
        #expect(banner.window === window)
        #expect(banner.frame.height > 0)
        // 中央の領域の中身（タブバー）は、バナーの下から始まる
        #expect(editorArea.safeAreaInsets.top >= insetWithoutBanner + banner.frame.height - 1)
        let bannerFrame = banner.convert(banner.bounds, to: nil)
        let contentTop = editorArea.convert(editorArea.safeAreaRect, to: nil).maxY
        #expect(contentTop <= bannerFrame.minY + 1)

        split.operationBanner.apply(nil)
        window.layoutIfNeeded()
        #expect(abs(editorArea.safeAreaInsets.top - insetWithoutBanner) < 1)
    }

    /// 読み込み済みでないウィンドウにはバナーを出さず、メニューの項目は一般の名前で無効
    @Test func windowWithoutRepositoryHasNoBanner() throws {
        let controller = try makeWindowController()
        defer { controller.window?.close() }
        controller.updateOperationBanner()
        #expect(controller.splitViewController.operationBanner.isHidden)
        #expect(controller.operationBannerContent == nil)

        let menu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[4].submenu)
        let abort = try #require(menu.items.first { $0.action == #selector(WorkspaceWindowController.abortInProgressOperation(_:)) })
        #expect(!controller.validateMenuItem(abort))
        #expect(abort.title == OperationBannerPresentation.menuTitle(.abort, operation: nil))
        #expect(abort.toolTip == OperationBannerPresentation.reason(.unavailable))
    }

    // MARK: - メニュー

    /// ソース管理の「新しいブランチ…」の後に、続行、スキップ、中止… が区切りに挟まれて並ぶ。キー等価は付けない
    @Test func sourceControlMenuHasOperationCommands() throws {
        let menu = try #require(MainMenuBuilder(appName: "MiketaReviewer").build().menu.items[4].submenu)
        let actions = menu.items.map(\.action)
        let newBranch = try #require(actions.firstIndex(of: #selector(WorkspaceWindowController.createNewBranch(_:))))
        #expect(menu.items[newBranch + 1].isSeparatorItem)
        #expect(actions[(newBranch + 2)...(newBranch + 4)] == [
            #selector(WorkspaceWindowController.continueInProgressOperation(_:)),
            #selector(WorkspaceWindowController.skipInProgressOperation(_:)),
            #selector(WorkspaceWindowController.abortInProgressOperation(_:)),
        ])
        #expect(menu.items[newBranch + 5].isSeparatorItem)
        #expect(actions[newBranch + 6] == #selector(WorkspaceWindowController.createGitRepository(_:)))
        for item in menu.items[(newBranch + 2)...(newBranch + 4)] {
            #expect(item.keyEquivalent.isEmpty)
            #expect(item.target == nil)
        }
        // バナーのボタンも同じセレクタ
        #expect(OperationBannerContent.Command.allCases.map(\.action) == Array(actions[(newBranch + 2)...(newBranch + 4)]))
    }

    /// メニューの名前は、いまの操作に合わせる
    @Test func menuTitlesFollowOperation() {
        #expect(OperationBannerPresentation.menuTitle(.continue, operation: .merge) == OperationBannerPresentation.commitMerge)
        let continues = [InProgressOperation.rebase, .cherryPick, .revert].map { OperationBannerPresentation.menuTitle(.continue, operation: $0) }
        let aborts = InProgressOperation.allCases.map { OperationBannerPresentation.menuTitle(.abort, operation: $0) }
        #expect(Set(continues).count == 3)
        #expect(Set(aborts).count == 4)
        #expect(aborts.allSatisfy { $0.hasSuffix("…") })
        #expect(!continues.contains(OperationBannerPresentation.menuTitle(.continue, operation: nil)))
    }

    // MARK: - シートと失敗

    /// 中止の確認は「キャンセル」が既定で、「中止」は破壊的な操作のボタン（既定にしない）
    @Test func abortConfirmationDefaultsToCancel() {
        let alert = SourceControlAlert.makeAbortAlert(.rebase)
        #expect(alert.messageText == OperationBannerPresentation.abortConfirmationTitle(.rebase))
        #expect(alert.informativeText == OperationBannerPresentation.abortConfirmationText)
        #expect(alert.buttons.count == 2)
        #expect(alert.buttons[0].keyEquivalent == "\r")
        #expect(alert.buttons[0].accessibilityIdentifier() == SourceControlAlert.Identifier.abortCancel)
        #expect(alert.buttons[1].title == OperationBannerPresentation.abortButton)
        #expect(alert.buttons[1].keyEquivalent.isEmpty)
        #expect(alert.buttons[1].hasDestructiveAction)
        #expect(alert.buttons[1].accessibilityIdentifier() == SourceControlAlert.Identifier.abortConfirm)
    }

    /// 失敗の題は操作と指示ごと。git の出力は「詳細を表示」に入る。キャンセルなら知らせない
    @Test func failureContent() throws {
        let record = CommandRecord(
            startedAt: Date(), duration: .milliseconds(10), executable: URL(filePath: "/usr/bin/git"),
            arguments: ["rebase", "--continue"], workingDirectory: URL(filePath: "/tmp"),
            status: .exited(1), standardOutputTail: Data(), standardErrorTail: Data("error: could not apply 1234567... Change\n".utf8),
            isStandardErrorTruncated: false, origin: .user
        )
        let content = try #require(ErrorPresenter.content(forOperation: .rebase, action: .continue, error: GitError.commandFailed(record)))
        #expect(content.message == OperationBannerPresentation.failureTitle(.continue, operation: .rebase))
        #expect(content.informativeText.contains("could not apply"))
        #expect(content.details?.contains("rebase --continue") == true)

        let busy = try #require(ErrorPresenter.content(forOperation: .merge, action: .abort, error: RemoteOperationError.busy))
        #expect(busy.informativeText == SourceControlPresentation.reason(.busy))
        #expect(ErrorPresenter.content(forOperation: .merge, action: .abort, error: CancellationError()) == nil)

        var titles: Set<String> = []
        for operation in [InProgressOperation.rebase, .cherryPick, .revert] {
            for action in OperationAction.allCases {
                titles.insert(OperationBannerPresentation.failureTitle(action, operation: operation))
            }
        }
        // スキップの題は操作によらない
        #expect(titles.count == 3 * 2 + 1)
    }
}
