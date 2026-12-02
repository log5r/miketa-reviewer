import Foundation

/// キーボードで選択を移したときに、プレビューで開く要求を出す時期を決める（仕様 ED-10、計画 8 章 E1、設計書 2.5）。
///
/// キーを押し続けている間は出さず、選択が止まってから出す。
/// - 選択を移したキーを離してから `releaseDelay` の間、選択が変わらなければ出す
/// - キーを離したことを受け取れなかったとき（押したままほかのアプリに切り替えたなど）は、
///   最後のキー入力から `keyUpTimeout` で出す
///
/// 時刻は引数で受け取り、時計を持たない（テストは時刻を直接渡す）。
nonisolated struct KeyboardSelectionSettling {
    /// キーを離してから要求を出すまでの間
    var releaseDelay: Duration = .milliseconds(100)
    /// キーを離したことを受け取れなかったときに、最後のキー入力から要求を出すまでの間
    var keyUpTimeout: Duration = .seconds(1)

    /// 要求を出すのを待っているか
    private(set) var isPending = false
    /// 選択を移したキー。離すまで押しているとみなす。離したら nil
    private(set) var heldKeyCode: UInt16?
    /// 要求を出す時刻。待っていなければ nil
    private(set) var deadline: ContinuousClock.Instant?

    /// `keyCode` のキーで選択が変わった
    mutating func selectionChanged(byKey keyCode: UInt16, at now: ContinuousClock.Instant) {
        isPending = true
        heldKeyCode = keyCode
        deadline = now.advanced(by: keyUpTimeout)
    }

    /// 待っている間にキーが押された（押し続けたときの繰り返しを含む）
    mutating func keyPressed(_ keyCode: UInt16, at now: ContinuousClock.Instant) {
        guard isPending else { return }
        heldKeyCode = keyCode
        deadline = now.advanced(by: keyUpTimeout)
    }

    /// 待っている間にキーが離された。選択を移したキーでなければ何もしない
    mutating func keyReleased(_ keyCode: UInt16, at now: ContinuousClock.Instant) {
        guard isPending, keyCode == heldKeyCode else { return }
        heldKeyCode = nil
        deadline = now.advanced(by: releaseDelay)
    }

    /// `now` が要求を出す時刻を過ぎていれば、待つのをやめて true を返す
    mutating func fireIfDue(at now: ContinuousClock.Instant) -> Bool {
        guard isPending, let deadline, now >= deadline else { return false }
        cancel()
        return true
    }

    /// 待つのをやめる（クリックで開いたとき、ビューが消えるとき）
    mutating func cancel() {
        isPending = false
        heldKeyCode = nil
        deadline = nil
    }
}
