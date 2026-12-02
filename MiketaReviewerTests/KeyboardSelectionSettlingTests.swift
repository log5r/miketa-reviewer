import Foundation
@testable import MiketaReviewer
import Testing

/// キーボードで選択を移したときに、プレビューの要求を出す時期（仕様 ED-10、計画 8 章 E1）。
struct KeyboardSelectionSettlingTests {
    private let start = ContinuousClock.now
    private let down: UInt16 = 125
    private let up: UInt16 = 126

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        start.advanced(by: .milliseconds(milliseconds))
    }

    /// `#expect` の中では値を変えられないので、外で呼んで結果だけを返す
    private func fire(_ settling: inout KeyboardSelectionSettling, at instant: ContinuousClock.Instant) -> Bool {
        settling.fireIfDue(at: instant)
    }

    private func makeSettling() -> KeyboardSelectionSettling {
        KeyboardSelectionSettling(releaseDelay: .milliseconds(100), keyUpTimeout: .seconds(1))
    }

    @Test func firesAfterKeyIsReleasedAndSelectionStops() {
        var settling = makeSettling()
        settling.selectionChanged(byKey: down, at: at(0))
        #expect(!fire(&settling, at: at(50)))

        settling.keyReleased(down, at: at(80))
        #expect(!fire(&settling, at: at(170)))
        #expect(fire(&settling, at: at(180)))
        // 1 回だけ
        #expect(!settling.isPending)
        #expect(!fire(&settling, at: at(500)))
    }

    /// 押し続けている間（繰り返しで選択が移り続ける間）は出さない
    @Test func doesNotFireWhileKeyIsHeld() {
        var settling = makeSettling()
        settling.selectionChanged(byKey: down, at: at(0))
        // 繰り返し: 押したままなので、離すまでの上限（1 秒）より前には出さない
        for time in stride(from: 400, through: 3000, by: 50) {
            settling.keyPressed(down, at: at(time))
            settling.selectionChanged(byKey: down, at: at(time))
            #expect(!fire(&settling, at: at(time + 40)))
        }
        settling.keyReleased(down, at: at(3020))
        #expect(fire(&settling, at: at(3120)))
    }

    /// 端に着いて選択が変わらなくなっても、押している間（繰り返しが届く間）は出さない
    @Test func repeatsWithoutSelectionChangeKeepWaiting() {
        var settling = makeSettling()
        settling.selectionChanged(byKey: down, at: at(0))
        for time in stride(from: 500, through: 2500, by: 500) {
            settling.keyPressed(down, at: at(time))
            #expect(!fire(&settling, at: at(time + 400)))
        }
    }

    /// 続けて叩いたときは、最後に離してから出す
    @Test func quickTapsFireOnceAfterTheLastRelease() {
        var settling = makeSettling()
        var fired = 0
        for tap in 0..<5 {
            let time = tap * 60
            settling.selectionChanged(byKey: down, at: at(time))
            settling.keyReleased(down, at: at(time + 30))
            if fire(&settling, at: at(time + 59)) { fired += 1 }
        }
        #expect(fired == 0)
        #expect(fire(&settling, at: at(4 * 60 + 130)))
    }

    /// 別のキーを離しても、選択を移したキーを押している間は出さない
    @Test func releasingAnotherKeyDoesNotCount() {
        var settling = makeSettling()
        settling.selectionChanged(byKey: down, at: at(0))
        settling.keyReleased(up, at: at(10))
        #expect(!fire(&settling, at: at(200)))
        #expect(settling.heldKeyCode == down)
    }

    /// 離したことを受け取れなかったときは、最後のキー入力から上限の時間で出す
    @Test func firesAfterTimeoutWhenKeyUpIsLost() {
        var settling = makeSettling()
        settling.selectionChanged(byKey: down, at: at(0))
        #expect(!fire(&settling, at: at(999)))
        #expect(fire(&settling, at: at(1000)))
    }

    @Test func cancelStopsWaiting() {
        var settling = makeSettling()
        settling.selectionChanged(byKey: down, at: at(0))
        settling.keyReleased(down, at: at(10))
        settling.cancel()
        #expect(settling.deadline == nil)
        #expect(!fire(&settling, at: at(5000)))
    }

    /// 待っていないときのキー入力では何も始まらない
    @Test func keysWithoutSelectionChangeAreIgnored() {
        var settling = makeSettling()
        settling.keyPressed(down, at: at(0))
        settling.keyReleased(down, at: at(10))
        #expect(!settling.isPending)
        #expect(settling.deadline == nil)
    }
}
