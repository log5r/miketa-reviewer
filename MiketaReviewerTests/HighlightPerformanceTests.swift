import AppKit
import Foundation
@testable import MiketaReviewer
import SyntaxKit
import Testing
import WorkspaceKit

/// エディタへのハイライトの適用の計測（計画 T17。仕様 10.5、10.6、NFR-04）。画面外のビューで測る。
///
/// 環境変数 `MIKETA_PERF=1` のときだけ動く。xcodebuild からは `TEST_RUNNER_MIKETA_PERF=1` で渡す:
///
///     TEST_RUNNER_MIKETA_PERF=1 xcodebuild test -project MiketaReviewer.xcodeproj -scheme MiketaReviewer \
///         -destination 'platform=macOS' -only-testing:MiketaReviewerTests/HighlightPerformanceTests
///
/// 上限は置かず、計測値を標準出力に書く（計測する機械と構成で大きく変わるため）。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MIKETA_PERF"] == "1"))
@MainActor
struct HighlightPerformanceTests {
    @Test func hundredThousandLines() async throws {
        let text = Self.swiftSource(lineCount: 100_000)
        let fixture = try await EditorTestSupport.makeEditor(text, size: NSSize(width: 900, height: 700))
        fixture.editor.layoutSubtreeIfNeeded()
        let textView = fixture.textView
        // 中ほどを表示する
        let middle = (text as NSString).length / 2
        textView.scrollRangeToVisible(NSRange(location: middle, length: 0))
        fixture.editor.layoutSubtreeIfNeeded()
        let visible = try #require(Range(textView.engine.visibleCharacterRange()))

        let heartbeat = Heartbeat()
        heartbeat.start()
        let clock = ContinuousClock()

        // 開いてから表示範囲に色が付くまで
        let openStart = clock.now
        var firstPaint: Duration?
        let controller = SyntaxHighlightController(textView: textView, document: fixture.document, language: .swift)
        controller.didPaint = { range in
            if firstPaint == nil, range.overlaps(visible) { firstPaint = clock.now - openStart }
        }
        await controller.waitUntilIdle()
        let allPainted = clock.now - openStart
        let openMaxBlock = heartbeat.takeMaximumGap()

        // 1 文字の入力から、その行を塗り直すまで
        var typing: [Duration] = []
        // 表示範囲の 5 行目の、行頭から 8 文字目
        let lineIndex = fixture.document.lineIndex
        var caret = lineIndex.lineStart(lineIndex.line(containing: visible.lowerBound) + 5) + 8
        for _ in 0..<9 {
            var repainted: Duration?
            let start = clock.now
            let line = fixture.document.lineIndex.line(containing: caret)
            controller.didPaint = { range in
                if repainted == nil, range.contains(fixture.document.lineIndex.lineStart(line)) { repainted = clock.now - start }
            }
            textView.setSelectedRange(NSRange(location: caret, length: 0))
            textView.insertText("x", replacementRange: textView.selectedRange())
            await controller.waitUntilIdle()
            typing.append(repainted ?? clock.now - start)
            caret += 1
        }
        let typingMaxBlock = heartbeat.takeMaximumGap()
        heartbeat.stop()

        // 本文の写し（メインアクターで取る）
        let snapshotStart = clock.now
        _ = fixture.document.buffer.string.utf16.count
        let snapshot = clock.now - snapshotStart

        let sortedTyping = typing.sorted()
        print("""
            HighlightPerformanceTests 100,000 lines (\((text as NSString).length) UTF-16 units): \
            first visible paint \(ms(firstPaint)) ms, all painted \(ms(allPainted)) ms, \
            longest main-actor block while opening \(ms(openMaxBlock)) ms; \
            typing 1 char → repaint median \(ms(sortedTyping[sortedTyping.count / 2])) ms, max \(ms(sortedTyping.last)) ms, \
            longest main-actor block while typing \(ms(typingMaxBlock)) ms; text snapshot \(ms(snapshot)) ms
            """)
        #expect(firstPaint != nil)
        #expect(controller.unpainted.isEmpty)
    }

    private func ms(_ duration: Duration?) -> String {
        guard let duration else { return "-" }
        let value = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }

    /// 1 ミリ秒ごとに起きる Task。起きる間隔の最大から、メインアクターを止めた最長の時間を見積もる
    @MainActor
    final class Heartbeat {
        private var task: Task<Void, Never>?
        private var maximumGap: Duration = .zero

        func start() {
            let clock = ContinuousClock()
            task = Task { [weak self] in
                var last = clock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1))
                    let now = clock.now
                    // 眠った 1 ミリ秒を除く
                    let gap = now - last - .milliseconds(1)
                    if let self, gap > self.maximumGap { self.maximumGap = gap }
                    last = now
                }
            }
        }

        func takeMaximumGap() -> Duration {
            defer { maximumGap = .zero }
            return maximumGap
        }

        func stop() {
            task?.cancel()
        }
    }

    /// `SyntaxPerformanceTests` と同じ Swift のコードを繰り返した文書
    static func swiftSource(lineCount: Int) -> String {
        let block = """
            /// A sample type used to measure the highlighter.
            @MainActor
            final class Sample<Element: Hashable>: CustomStringConvertible {
                private var items: [Element] = []
                let name: String

                init(name: String) {
                    self.name = name
                }

                // Adds an item unless it is already present.
                func add(_ item: Element) -> Bool {
                    guard !items.contains(item) else { return false }
                    items.append(item)
                    return true
                }

                var description: String {
                    "Sample(\\(name), count: \\(items.count), ratio: \\(Double(items.count) / 3.5))"
                }

                static func make(_ values: [Element]) -> Sample {
                    let sample = Sample(name: "made")
                    for value in values where sample.add(value) {
                        print("added", value)
                    }
                    return sample
                }
            }

            """
        let blockLines = block.split(separator: "\n", omittingEmptySubsequences: false).count - 1
        var text = String(repeating: block, count: lineCount / blockLines)
        text += String(repeating: "let value = 1\n", count: lineCount - (lineCount / blockLines) * blockLines)
        return text
    }
}
