import AppKit
import DiffCore
import Foundation
import GitKit
@testable import MiketaReviewer
import Observation
import Synchronization
import Testing
import WorkspaceKit

/// 変更マーカーの相手の偽物。`base` を変えると購読に届く
@MainActor
@Observable
final class FakeChangeMarkerBaseProvider: ChangeMarkerBaseProviding {
    var base: ChangeMarkerBase?
    @ObservationIgnored var contents: Data?
    @ObservationIgnored private(set) var readCount = 0
    @ObservationIgnored private(set) var requestedPaths: [WorkspacePath] = []

    init(base: ChangeMarkerBase? = nil, contents: String? = nil) {
        self.base = base
        self.contents = contents.map { Data($0.utf8) }
    }

    func changeMarkerBase(for path: WorkspacePath) -> ChangeMarkerBase? {
        requestedPaths.append(path)
        return base
    }

    func readChangeMarkerBase(_ base: ChangeMarkerBase) async throws -> Data? {
        readCount += 1
        return contents
    }

    static let headBase = ChangeMarkerBase(commit: ObjectID(hex: String(repeating: "a", count: 40))!, path: RepoPath("a.txt"))
}

/// 比較を止めておく門。呼ばれた順に番号を振り、番号ごとに通す
final class ComparisonGate: Sendable {
    private struct State {
        var entered = 0
        var released: Set<Int> = []
        var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())

    var enteredCount: Int { state.withLock { $0.entered } }

    /// 比較の関数。門が開くまで待ってから比べる
    var compare: ChangeMarkerController.Comparing {
        { [self] base, text in
            let number = state.withLock { state in
                state.entered += 1
                return state.entered
            }
            await withCheckedContinuation { continuation in
                let resume = state.withLock { state -> Bool in
                    if state.released.contains(number) { return true }
                    state.waiting[number] = continuation
                    return false
                }
                if resume { continuation.resume() }
            }
            return try await ChangeMarkerComparison.compare(base: base, current: text)
        }
    }

    func release(_ number: Int) {
        let continuation = state.withLock { state in
            state.released.insert(number)
            return state.waiting.removeValue(forKey: number)
        }
        continuation?.resume()
    }
}

/// エディタのガターの変更マーカー（T50。設計書 8.1。仕様 ED-07、計画 2 の K9）
@MainActor
struct ChangeMarkerTests {
    private func makeController(
        _ fixture: EditorFixture,
        provider: FakeChangeMarkerBaseProvider,
        compare: ChangeMarkerController.Comparing? = nil
    ) -> ChangeMarkerController {
        let controller: ChangeMarkerController
        if let compare {
            controller = ChangeMarkerController(
                document: fixture.document, textView: fixture.textView, provider: provider,
                path: { WorkspacePath("a.txt")! }, delay: .zero, compare: compare
            )
        } else {
            controller = ChangeMarkerController(
                document: fixture.document, textView: fixture.textView, provider: provider,
                path: { WorkspacePath("a.txt")! }, delay: .zero
            )
        }
        controller.onChange = { [weak controller] in
            fixture.editor.gutter.changeMarkers = controller?.markers ?? []
        }
        return controller
    }

    /// 相手を読み、比べ終えるまで待つ
    private func settle(_ controller: ChangeMarkerController, provider: FakeChangeMarkerBaseProvider) async {
        await waitForCondition { controller.base == provider.base && (provider.base == nil || provider.readCount > 0) }
        await controller.waitUntilIdle()
    }

    // MARK: - 印と位置

    /// HEAD とバッファ（未保存の編集を含む）を比べ、ガターに印を描く。先頭と末尾の削除は行の境界に付く
    @Test func markersAreDrawnAtLineBoundaries() async throws {
        let head = "zero\none\ntwo\nthree\nfour\nfive\nsix\n"
        let fixture = try await EditorTestSupport.makeEditor("one\nTWO\nthree\nfour\nnew\nfive\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: head)
        let controller = makeController(fixture, provider: provider)
        await settle(controller, provider: provider)

        #expect(controller.isUpToDate)
        #expect(controller.markers == [
            ChangeMarker(kind: .deleted, lines: 0..<0, change: 0),
            ChangeMarker(kind: .modified, lines: 1..<2, change: 1),
            ChangeMarker(kind: .added, lines: 4..<5, change: 2),
            ChangeMarker(kind: .deleted, lines: 6..<6, change: 3),
        ])
        let gutter = fixture.editor.gutter
        #expect(gutter.changeMarkers == controller.markers)
        fixture.draw()

        let engine = fixture.textView.engine
        func lineTop(_ line: Int) throws -> CGFloat {
            let rect = try #require(engine.lineRect(forLine: line))
            return gutter.convert(NSPoint(x: 0, y: rect.minY), from: fixture.textView).y
        }
        func lineBottom(_ line: Int) throws -> CGFloat {
            let rect = try #require(engine.lineRect(forLine: line))
            return gutter.convert(NSPoint(x: 0, y: rect.maxY), from: fixture.textView).y
        }
        let lines = GutterLines.lines(in: engine.visibleCharacterRange(), lineIndex: fixture.document.lineIndex)
        let rects = try controller.markers.map { try #require(gutter.markerRect(for: $0, visibleLines: lines)) }
        // 先頭の削除は 0 行目の上端、末尾の削除は最後の行（6 行目の空の行）の上端 = 5 行目の下端
        let top0 = try lineTop(0), top1 = try lineTop(1), top3 = try lineTop(3), top4 = try lineTop(4)
        let bottom1 = try lineBottom(1), bottom5 = try lineBottom(5)
        #expect(abs(rects[0].midY - top0) < 0.5)
        #expect(abs(rects[3].midY - bottom5) < 0.5)
        // 変更と追加はその行の高さの帯。印は行番号の右の列にある
        #expect(abs(rects[1].minY - top1) < 0.5 && abs(rects[1].maxY - bottom1) < 0.5)
        #expect(abs(rects[2].minY - top4) < 0.5)
        #expect(rects.allSatisfy { $0.minX >= gutter.bounds.width - LineNumberGutter.markerColumnWidth })

        // クリックの位置から印を引ける
        #expect(gutter.marker(at: NSPoint(x: gutter.bounds.width - 3, y: rects[2].midY))?.marker == controller.markers[2])
        #expect(gutter.marker(at: NSPoint(x: 2, y: rects[2].midY)) == nil)
        #expect(gutter.marker(at: NSPoint(x: gutter.bounds.width - 3, y: top3 + 4)) == nil)
        controller.stop()
    }

    /// 印の行から引く（メニューの「現在の行の変更を表示」）
    @Test func markerAtLine() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\nB\nc\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\nc\nd\n")
        let controller = makeController(fixture, provider: provider)
        await settle(controller, provider: provider)
        #expect(controller.marker(atLine: 1)?.kind == .modified)
        #expect(controller.marker(atLine: 0) == nil)
        // 末尾の削除は、最後の行と、その後の空の行の両方から引ける
        #expect(controller.marker(atLine: 2)?.kind == .deleted)
        #expect(controller.marker(atLine: 3)?.kind == .deleted)
        controller.stop()
    }

    // MARK: - 元に戻す

    /// 「元に戻す」は HEAD の行への、アンドゥできるバッファの編集で、保存はしない
    @Test func revertIsAnUndoableEdit() async throws {
        let head = "a\nb\nc\n"
        let fixture = try await EditorTestSupport.makeEditor("a\nB\nc\n")
        let delegate = UndoManagerProvidingDelegate()
        fixture.textView.delegate = delegate
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: head)
        let controller = makeController(fixture, provider: provider)
        await settle(controller, provider: provider)
        let marker = try #require(controller.markers.first)

        #expect(controller.revert(marker))
        #expect(fixture.text == head)
        #expect(delegate.undoManager.undoActionName == ChangeMarkerPresentation.revertActionName)
        await controller.waitUntilIdle()
        #expect(controller.markers.isEmpty)

        delegate.undoManager.undo()
        #expect(fixture.text == "a\nB\nc\n")
        await controller.waitUntilIdle()
        #expect(controller.markers.map(\.kind) == [.modified])
        delegate.undoManager.redo()
        #expect(fixture.text == head)
        controller.stop()
    }

    /// 印が本文より古いとき（比べ直す前）は元に戻さない
    @Test func revertRequiresUpToDateMarkers() async throws {
        let gate = ComparisonGate()
        let fixture = try await EditorTestSupport.makeEditor("a\nB\nc\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\nc\n")
        let controller = makeController(fixture, provider: provider, compare: gate.compare)
        await waitForCondition { gate.enteredCount == 1 }
        gate.release(1)
        await controller.waitUntilIdle()
        let marker = try #require(controller.markers.first)

        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(!controller.isUpToDate)
        #expect(!controller.revert(marker))
        #expect(fixture.text == "xa\nB\nc\n")
        await waitForCondition { gate.enteredCount == 2 }
        gate.release(2)
        await controller.waitUntilIdle()
        controller.stop()
    }

    /// 相手が変わった後、読み直して比べ終えるまでは、前の相手の印で元に戻さない（コミットした内容を戻さない）
    @Test func revertWaitsForComparisonWithNewBase() async throws {
        let gate = ComparisonGate()
        let fixture = try await EditorTestSupport.makeEditor("a\nB\nc\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\nc\n")
        let controller = makeController(fixture, provider: provider, compare: gate.compare)
        await waitForCondition { gate.enteredCount == 1 }
        gate.release(1)
        await controller.waitUntilIdle()
        let marker = try #require(controller.markers.first)
        #expect(controller.isUpToDate)

        // 変更をコミットした（相手が変わった）。新しい相手との比較を止めている間
        provider.contents = Data("a\nB\nc\n".utf8)
        provider.base = ChangeMarkerBase(commit: ObjectID(hex: String(repeating: "b", count: 40))!, path: RepoPath("a.txt"))
        await waitForCondition { gate.enteredCount == 2 }
        #expect(controller.markers == [marker])
        #expect(!controller.isUpToDate)
        #expect(!controller.revert(marker))
        #expect(fixture.text == "a\nB\nc\n")

        gate.release(2)
        await controller.waitUntilIdle()
        #expect(controller.isUpToDate)
        #expect(controller.markers.isEmpty)
        controller.stop()
    }

    // MARK: - 計算し直し

    /// 続けて入力すると、古い本文の比較の結果は当てず、最後の本文の結果だけを当てる
    @Test func staleComparisonIsDiscarded() async throws {
        let gate = ComparisonGate()
        let fixture = try await EditorTestSupport.makeEditor("a\nb\nc\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\nc\n")
        let controller = makeController(fixture, provider: provider, compare: gate.compare)
        await waitForCondition { gate.enteredCount == 1 }
        gate.release(1)
        await controller.waitUntilIdle()
        #expect(controller.markers.isEmpty)
        #expect(controller.isUpToDate)

        // 1 回目の入力の比較を止めている間に、2 回目の入力
        fixture.textView.insertText("x\n", replacementRange: NSRange(location: 0, length: 0))
        await waitForCondition { gate.enteredCount == 2 }
        fixture.textView.insertText("y\n", replacementRange: NSRange(location: 6, length: 0))
        await waitForCondition { gate.enteredCount == 3 }

        // 1 回目の入力の結果が戻っても当てない
        gate.release(2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.markers.isEmpty)
        #expect(!controller.isUpToDate)

        gate.release(3)
        await controller.waitUntilIdle()
        #expect(controller.isUpToDate)
        #expect(controller.markers == [
            ChangeMarker(kind: .added, lines: 0..<1, change: 0),
            ChangeMarker(kind: .added, lines: 3..<4, change: 1),
        ])
        controller.stop()
    }

    /// IME の変換中は比べず、変換が終わってから比べる
    @Test func comparisonWaitsForMarkedText() async throws {
        let gate = ComparisonGate()
        let fixture = try await EditorTestSupport.makeEditor("a\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\n")
        let controller = makeController(fixture, provider: provider, compare: gate.compare)
        await waitForCondition { gate.enteredCount == 1 }
        gate.release(1)
        await controller.waitUntilIdle()

        fixture.textView.setSelectedRange(NSRange(location: 2, length: 0))
        fixture.textView.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await controller.waitUntilIdle()
        #expect(gate.enteredCount == 1)

        gate.release(2)
        fixture.textView.insertText("日本", replacementRange: fixture.textView.markedRange())
        await controller.waitUntilIdle()
        #expect(gate.enteredCount == 2)
        #expect(fixture.text == "a\n日本")
        #expect(controller.markers == [ChangeMarker(kind: .added, lines: 1..<2, change: 0)])
        controller.stop()
    }

    /// 相手が変わったら読み直し、相手がなくなったら印を消す。同じ相手なら読み直さない
    @Test func baseChangesReloadAndClear() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\nB\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\n")
        let controller = makeController(fixture, provider: provider)
        await settle(controller, provider: provider)
        #expect(controller.markers.map(\.kind) == [.modified])
        #expect(provider.readCount == 1)

        // 同じ相手の通知では読み直さない
        controller.baseDidChange(FakeChangeMarkerBaseProvider.headBase)
        await controller.waitUntilIdle()
        #expect(provider.readCount == 1)

        // コミットした（相手が変わった）
        provider.contents = Data("a\nB\n".utf8)
        provider.base = ChangeMarkerBase(commit: ObjectID(hex: String(repeating: "b", count: 40))!, path: RepoPath("a.txt"))
        await waitForCondition { provider.readCount == 2 }
        await controller.waitUntilIdle()
        #expect(controller.markers.isEmpty)
        #expect(controller.comparison != nil)

        // 未追跡になった、制限モードになった（相手がない）
        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        await controller.waitUntilIdle()
        #expect(!controller.markers.isEmpty)
        provider.base = nil
        await waitForCondition { controller.comparison == nil }
        #expect(controller.markers.isEmpty)
        #expect(fixture.editor.gutter.changeMarkers.isEmpty)
        controller.stop()
    }

    /// 相手がない（制限モード、リポジトリでない、未追跡）なら読まず、印を出さない
    @Test func noBaseNeverReads() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\n")
        let provider = FakeChangeMarkerBaseProvider(base: nil, contents: "b\n")
        let controller = makeController(fixture, provider: provider)
        await waitForCondition { !provider.requestedPaths.isEmpty }
        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        await controller.waitUntilIdle()
        #expect(provider.readCount == 0)
        #expect(controller.markers.isEmpty)
        #expect(controller.comparison == nil)
        controller.stop()
    }

    /// バイナリの相手には印を出さない
    @Test func binaryBaseHasNoMarkers() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase)
        provider.contents = Data([0x00, 0x01, 0x02, 0x0A])
        let controller = makeController(fixture, provider: provider)
        await settle(controller, provider: provider)
        #expect(controller.comparison == nil)
        #expect(controller.markers.isEmpty)
        controller.stop()
    }

    /// 止めたら印を消し、編集を受けない
    @Test func stopClearsMarkers() async throws {
        let fixture = try await EditorTestSupport.makeEditor("a\nB\n")
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\n")
        let controller = makeController(fixture, provider: provider)
        await settle(controller, provider: provider)
        #expect(!fixture.editor.gutter.changeMarkers.isEmpty)
        controller.stop()
        #expect(fixture.editor.gutter.changeMarkers.isEmpty)
        #expect(fixture.textView.changeMarkerController == nil)
        fixture.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        await controller.waitUntilIdle()
        #expect(controller.markers.isEmpty)
    }

    // MARK: - ポップオーバーと読み上げ

    /// ポップオーバーはその変更だけの差分（インライン）と「元に戻す」を出す
    @Test func popoverShowsOnlyTheChange() async throws {
        let base = ChangeMarkerBaseText("a\nb\nc\nd\ne\nf\ng\nh\ni\n")
        let comparison = try await ChangeMarkerComparison.compare(base: base, current: "a\nB\nc\nd\ne\nf\ng\nH\ni\n")
        let marker = try #require(comparison.markers.last)
        var reverted: [ChangeMarker] = []
        let popover = ChangeMarkerPopoverController(
            comparison: comparison, marker: marker, title: "a.txt",
            style: EditorTextStyle(font: .monospacedSystemFont(ofSize: 12, weight: .regular), tabWidth: 4),
            language: nil, canRevert: true, onRevert: { reverted.append($0) }
        )
        _ = popover.view
        #expect(popover.diffViewController.rows.rows == [
            .context(old: 4, new: 4),
            .context(old: 5, new: 5),
            .context(old: 6, new: 6),
            .removed(old: 7),
            .added(new: 7),
            .context(old: 8, new: 8),
        ])
        #expect(popover.revertButton.isEnabled)
        popover.revertButton.performClick(nil)
        #expect(reverted == [marker])
    }

    /// 印の読み上げと、ローターの項目の範囲
    @Test func accessibilityDescriptionsAndRotorRanges() {
        let lineIndex = LineIndex("a\nb\nc\n")
        #expect(ChangeMarkerPresentation.description(of: ChangeMarker(kind: .added, lines: 1..<3, change: 0), lineCount: 4)
            == String(localized: "Added lines \(2)–\(3)"))
        #expect(ChangeMarkerPresentation.description(of: ChangeMarker(kind: .modified, lines: 0..<1, change: 0), lineCount: 4)
            == String(localized: "Changed line \(1)"))
        #expect(ChangeMarkerPresentation.description(of: ChangeMarker(kind: .deleted, lines: 0..<0, change: 0), lineCount: 4)
            == String(localized: "Lines deleted before line \(1)"))
        #expect(ChangeMarkerPresentation.description(of: ChangeMarker(kind: .deleted, lines: 3..<3, change: 0), lineCount: 4)
            == String(localized: "Lines deleted after line \(3)"))

        #expect(ChangeMarkerRotor.targetRange(of: ChangeMarker(kind: .added, lines: 1..<3, change: 0), in: lineIndex)
            == NSRange(location: 2, length: 4))
        #expect(ChangeMarkerRotor.targetRange(of: ChangeMarker(kind: .deleted, lines: 3..<3, change: 0), in: lineIndex)
            == NSRange(location: 6, length: 0))
    }

    /// ソース管理のメニューに、キーボードと VoiceOver から開く入口がある
    @Test func sourceControlMenuHasShowChange() throws {
        let mainMenu = MainMenuBuilder(appName: "MiketaReviewer").build()
        let menu = try #require(mainMenu.menu.items[4].submenu)
        let item = try #require(menu.items.first { $0.action == #selector(DocumentViewController.showChangeForCurrentLine(_:)) })
        #expect(item.title == ChangeMarkerPresentation.showChangeMenuTitle)
        #expect(item.keyEquivalent.isEmpty)
    }
}

/// タブのエディタの画面での変更マーカー（T50）。持ち主と寿命、ポップオーバー、元に戻す
@MainActor
final class DocumentChangeMarkerTests {
    private let temporaryDirectory: URL
    private var fixtures: [EditorTabsFixture] = []

    init() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "DocumentChangeMarkerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makeFixture(_ files: [String: String]) throws -> EditorTabsFixture {
        let fixture = try EditorTabsFixture(files: files.mapValues { Data($0.utf8) }, in: temporaryDirectory)
        fixtures.append(fixture)
        return fixture
    }

    /// 相手の口があれば、文書を載せたときに印を出す。メニューの入口からポップオーバーを出し、元に戻すとエディタに戻る。
    /// タブを閉じると止まる
    @Test func editorShowsMarkersAndReverts() async throws {
        defer { fixtures.forEach { $0.tearDown() } }
        let fixture = try makeFixture(["a.txt": "a\nB\nc\n"])
        let provider = FakeChangeMarkerBaseProvider(base: FakeChangeMarkerBaseProvider.headBase, contents: "a\nb\nc\n")
        fixture.tabs.changeMarkerBaseProvider = provider
        let document = await fixture.open("a.txt", .pinned)
        let controller = try fixture.controller(for: document)
        let markers = try #require(controller.changeMarkerController)
        let editor = try #require(controller.editor)
        // 相手を読み始めるまで待ち、読み込みと比較（メインアクターの外）は終わるまで待つ（時間の上限で切らない。CI は遅い）
        await waitForCondition { provider.readCount > 0 }
        await markers.waitUntilIdle()
        #expect(editor.gutter.changeMarkers == [ChangeMarker(kind: .modified, lines: 1..<2, change: 0)])
        #expect(provider.requestedPaths.last == WorkspacePath("a.txt"))
        #expect(editor.textView.accessibilityCustomRotors().map(\.label) == [ChangeMarkerPresentation.rotorLabel])

        // 挿入位置の行に印があるときだけ、メニューの入口が有効
        let item = NSMenuItem(title: "", action: #selector(DocumentViewController.showChangeForCurrentLine(_:)), keyEquivalent: "")
        editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!controller.validateMenuItem(item))
        editor.textView.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(controller.validateMenuItem(item))
        controller.showChangeForCurrentLine(nil)
        let popover = try #require(controller.changeMarkerPopover)
        let content = try #require(popover.contentViewController as? ChangeMarkerPopoverController)
        #expect(content.revertButton.isEnabled)

        content.revertButton.performClick(nil)
        #expect(editor.textView.string == "a\nb\nc\n")
        #expect(document.hasUnsavedChanges)
        await markers.waitUntilIdle()
        #expect(editor.gutter.changeMarkers.isEmpty)

        controller.stopBackgroundWork()
        #expect(markers.isStopped)
    }

    /// 相手の口がなければ（ウィンドウの外で使うエディタ）、印を作らない
    @Test func noProviderNoMarkers() async throws {
        defer { fixtures.forEach { $0.tearDown() } }
        let fixture = try makeFixture(["a.txt": "a\n"])
        let document = await fixture.open("a.txt", .pinned)
        let controller = try fixture.controller(for: document)
        #expect(controller.changeMarkerController == nil)
    }
}

/// 条件が満たされるまで、メインアクターを譲りながら待つ（上限 5 秒）
@MainActor
private func waitForCondition(_ condition: @MainActor () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}
