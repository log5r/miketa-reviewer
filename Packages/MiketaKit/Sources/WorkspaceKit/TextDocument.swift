import Foundation
import Observation

/// 文書の本文を持つバッファ（設計書 8.1）。アプリが textStorage で実装する（T10）。
///
/// 位置と範囲は UTF-16 単位。実装は、文字が変わるたびに（属性だけの変化を除く）、変化を
/// `TextDocument.bufferDidChange(editedRange:changeInLength:)` に知らせる。`replaceCharacters(in:with:)`
/// による変化も同じ経路で知らせる。
@MainActor
public protocol TextBuffer: AnyObject {
    /// 本文の長さ（UTF-16 単位）
    var length: Int { get }
    /// 本文全体の写し。保存の写し（`TextDocument.makeSaveSnapshot()`）でメインアクターの外へ渡すので、
    /// 後の編集で変わらない値を返す
    var string: String { get }
    /// UTF-16 範囲の部分文字列
    func substring(in range: Range<Int>) -> String
    /// UTF-16 範囲を置き換える
    func replaceCharacters(in range: Range<Int>, with string: String)
    /// 続けて入力した文字を 1 つのアンドゥの単位にまとめるのを、ここで切る（T12）。
    /// 保存の写しを取る直前に `TextDocument` が呼ぶ。まとめを切らないと、保存の後に打った文字が保存の前の単位に入り、
    /// 未保存の変更として数えられない（設計書 8.1）。既定の実装は何もしない
    func breakUndoCoalescing()
    /// 利用者の入力でない置き換え（T13 の読み直し、「ディスクの内容を読み込む」、そのアンドゥ・リドゥ）。
    /// 本文を表示しているエディタは、選択とスクロールの位置を保つ（設計書 8.1）。既定の実装は `replaceCharacters(in:with:)`
    func replaceCharactersKeepingView(in range: Range<Int>, with string: String)
}

extension TextBuffer {
    public func breakUndoCoalescing() {}

    public func replaceCharactersKeepingView(in range: Range<Int>, with string: String) {
        replaceCharacters(in: range, with: string)
    }
}

/// テキスト文書のモデル（設計書 8.1）。エンコーディング、BOM、改行コード、インデントの種類、
/// ディスク上の指紋と、行頭オフセットの表を持つ。本文は持たず、`TextBuffer` 越しに読み書きする。
///
/// ファイルを開く流れ: ホストが読んだ `Data` を `TextFileDecoder.decode(_:)` で判定・復号し、
/// アプリが `DecodedText.text` でバッファを作ってから、この型を作る。
///
/// 未保存の状態（T12。設計書 8.1）: 文書ごとの `undoManager` の通知から変更の回数を数え（最上位のグループが閉じたら +1、
/// アンドゥで −1、リドゥで +1）、保存が成功したときの回数（保存時点）と比べる。アンドゥで保存時点に戻ると未保存が消える。
/// アンドゥに積まれずにバッファが変わったときは、次に回数が動くまで未保存として扱う。
@MainActor
@Observable
public final class TextDocument {
    /// 本文のバッファ
    @ObservationIgnored public let buffer: any TextBuffer
    /// 文書ごとのアンドゥの履歴（T12）。エディタが `NSTextViewDelegate.undoManager(for:)` で返す
    @ObservationIgnored public let undoManager = UndoManager()
    /// 未保存の変更があるか（T12）。値が変わったときだけ書く
    public private(set) var hasUnsavedChanges = false
    /// 変更の回数。最上位のアンドゥのグループが閉じたら +1、アンドゥで −1、リドゥで +1
    @ObservationIgnored public private(set) var changeCount = 0
    /// 保存時点の変更の回数。nil なら保存時点にはもう戻れない（保存するまで未保存）
    @ObservationIgnored private var savedChangeCount: Int? = 0
    /// アンドゥに積まれずにバッファが変わった（次に回数が動くか、保存が成功するまで未保存として扱う）
    @ObservationIgnored private var hasUncountedEdits = false
    /// 本文の版。バッファが変わるたびに増える（購読しない）。保存の写しの後や、閉じるときの確認で「保存しない」を
    /// 選んだ後に変わったかを見る（T12。設計書 2.2）
    @ObservationIgnored public private(set) var contentRevision: UInt64 = 0
    /// 最上位のアンドゥのグループが開いたときの本文の版（グループの中で本文が変わったかを見る）
    @ObservationIgnored private var revisionAtGroupOpen: UInt64 = 0
    /// 開いているグループの中の変化を含む写しを書けた。そのグループが閉じたときに、回数と版がこの値なら保存時点にする
    @ObservationIgnored private var savedPointAwaitingGroupClose: (changeCount: Int, revision: UInt64)?
    /// UndoManager の通知の購読
    @ObservationIgnored private var undoObservers: [any NSObjectProtocol] = []
    /// 保存に使うエンコーディングと BOM の有無。変えるのは `changeFormat(to:)` だけ
    public private(set) var format: TextFormat
    /// 開いた（直前に読み込んだ）内容を `format` で書き戻すと、元のバイト列にそのまま戻るか（`DecodedText`）。
    /// false の間は、触れていない行の元のバイト列を保つための行の追跡を持つ。`changeFormat(to:)` の後は true
    public private(set) var roundTripsExactly: Bool
    /// インデントの種類。開いたときに判定する。判定できなければ nil（設定の既定に従う）
    public internal(set) var indentation: Indentation?
    /// ディスク上の指紋。開いたとき、保存の直後、再読み込みの後に記録する
    public internal(set) var diskFingerprint: DiskFingerprint
    /// 行頭オフセットの表。バッファの変化のたびに差分で更新する
    public private(set) var lineIndex: LineIndex

    /// 行の追跡。`roundTripsExactly` が false のときだけ持つ
    @ObservationIgnored private var preservation: LinePreservation?
    /// 写しを取ってから結果を知らされるまでの保存
    @ObservationIgnored private var pendingSave: PendingSave?
    @ObservationIgnored private var lastSnapshotID: UInt64 = 0

    private struct PendingSave {
        let id: UInt64
        /// 写しを取る前の追跡。失敗したときに戻す
        let previousPreservation: LinePreservation?
        /// 写しを取ったときの変更の回数
        let changeCount: Int
        /// 書いている間に、写しの回数より前に戻ってから新しく積まれた（写しの時点のグループが積み替わり、もう戻れない）
        var snapshotPointReplaced = false
    }

    /// - Precondition: `buffer` の本文が `decoded.text` と同じであること
    public init(decoded: DecodedText, diskFingerprint: DiskFingerprint, buffer: any TextBuffer) {
        precondition(buffer.length == decoded.lineIndex.utf16Length, "バッファの長さが復号した内容と違う")
        self.buffer = buffer
        format = decoded.format
        roundTripsExactly = decoded.roundTripsExactly
        indentation = decoded.indentation
        self.diskFingerprint = diskFingerprint
        lineIndex = decoded.lineIndex
        preservation = Self.preservation(for: decoded)
        observeUndoManager()
    }

    isolated deinit {
        for observer in undoObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private static func preservation(for decoded: DecodedText) -> LinePreservation? {
        guard !decoded.roundTripsExactly, let contents = decoded.originalContents else { return nil }
        return LinePreservation(base: contents, lineCount: decoded.lineIndex.lineCount)
    }

    /// 改行コードごとの数。多数派と混在の判定に使う
    public var lineEndingStatistics: LineEndingStatistics {
        lineIndex.lineEndingStatistics
    }

    /// 新しく入力する改行に使う改行コード（多数派。改行がない文書は LF。仕様 ED-05）
    public var newLineEnding: LineEnding {
        lineEndingStatistics.dominant ?? .lf
    }

    /// バッファの文字が変わったことを知らせる。値は NSTextStorage の `editedRange` と `changeInLength` と同じ意味
    /// （`editedRange` は変化後の本文での範囲）。
    public func bufferDidChange(editedRange: Range<Int>, changeInLength: Int) {
        let oldRange = editedRange.lowerBound..<(editedRange.upperBound - changeInLength)
        let inserted = Array(buffer.substring(in: editedRange).utf16)
        guard !oldRange.isEmpty || !inserted.isEmpty else { return }
        let replacement = lineIndex.applyReplacement(oldRange, units: inserted)
        preservation?.apply(replacement)
        assert(lineIndex.utf16Length == buffer.length, "行頭の表がバッファと食い違った")
        contentRevision &+= 1
        // アンドゥ・リドゥでない変化は、次に回数が動くまで未保存として扱う。グループの外の変化（まとめている入力の続き、
        // IME の変換中の文字列、アンドゥに積まない書き換え）は回数に入らず、グループの中の変化はグループが閉じる
        // （イベントの終わり）まで回数に入らないため
        if !undoManager.isUndoing, !undoManager.isRedoing {
            hasUncountedEdits = true
            updateHasUnsavedChanges()
        }
    }

    // MARK: - 未保存の状態（T12。設計書 8.1）

    private func observeUndoManager() {
        let center = NotificationCenter.default
        let handlers: [(Notification.Name, @MainActor (TextDocument) -> Void)] = [
            (.NSUndoManagerDidOpenUndoGroup, { $0.undoGroupDidOpen() }),
            (.NSUndoManagerDidCloseUndoGroup, { $0.undoGroupDidClose() }),
            (.NSUndoManagerDidUndoChange, { $0.recordChange(by: -1) }),
            (.NSUndoManagerDidRedoChange, { $0.recordChange(by: 1) }),
        ]
        undoObservers = handlers.map { name, handler in
            // UndoManager はメインアクターの型で、通知は送った（メインの）スレッドで同期に届く
            center.addObserver(forName: name, object: undoManager, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }
        }
    }

    /// 最上位のグループが開いた
    private func undoGroupDidOpen() {
        guard undoManager.groupingLevel == 1 else { return }
        revisionAtGroupOpen = contentRevision
    }

    /// 開いている最上位のグループの中で本文が変わったか
    private var hasEditsInOpenGroup: Bool {
        undoManager.groupingLevel > 0 && contentRevision != revisionAtGroupOpen
    }

    /// グループが閉じた。入れ子のグループは、最上位が閉じたときだけ数える
    private func undoGroupDidClose() {
        guard undoManager.groupingLevel == 0 else { return }
        recordChange(by: 1)
    }

    private func recordChange(by delta: Int) {
        // 保存時点より前に戻ってから新しく積むと、保存時点の状態のグループは積み替わり、もう戻れない
        if delta > 0, !undoManager.isRedoing, let saved = savedChangeCount, changeCount < saved {
            savedChangeCount = nil
        }
        // 書いている間の写しの時点も同じ（保存が成功したときに見る）
        if delta > 0, !undoManager.isRedoing, let pending = pendingSave, changeCount < pending.changeCount {
            pendingSave?.snapshotPointReplaced = true
        }
        changeCount += delta
        hasUncountedEdits = false
        // 開いていたグループの中の変化を書いた後で、そのグループが閉じた（その後に変化がなければ、書いた内容の時点）
        if let awaiting = savedPointAwaitingGroupClose {
            savedPointAwaitingGroupClose = nil
            if delta > 0, !undoManager.isRedoing, changeCount == awaiting.changeCount, contentRevision == awaiting.revision {
                savedChangeCount = changeCount
            }
        }
        updateHasUnsavedChanges()
    }

    private func updateHasUnsavedChanges() {
        let value = hasUncountedEdits || changeCount != savedChangeCount
        if hasUnsavedChanges != value {
            hasUnsavedChanges = value
        }
    }

    // MARK: - 保存（設計書 8.1）

    /// 保存のための写しを取る。`TextSaveSnapshot.encode()` でバイト列を作ってホストで書き、
    /// 結果を `saveDidSucceed(_:writtenContents:stamp:)` か `saveDidFail(_:)` で知らせる。
    /// 写しの後の編集は、そのまま次の保存に反映される。
    ///
    /// - Precondition: 前の写しの結果を知らせ終えていること
    public func makeSaveSnapshot() -> TextSaveSnapshot {
        precondition(pendingSave == nil, "前の保存の結果を知らせていない")
        // 写しの後に打った文字が、写しの前のアンドゥの単位に入らないようにする（未保存として数えるため）
        buffer.breakUndoCoalescing()
        lastSnapshotID += 1
        let snapshot = TextSaveSnapshot(
            text: buffer.string,
            format: format,
            id: lastSnapshotID,
            lineIndex: lineIndex,
            preservation: preservation,
            changeCount: changeCount,
            contentRevision: contentRevision,
            includesOpenGroupEdits: hasEditsInOpenGroup
        )
        assert(snapshot.text.utf16.count == lineIndex.utf16Length, "写しが行頭の表と食い違った")
        pendingSave = PendingSave(id: lastSnapshotID, previousPreservation: preservation, changeCount: changeCount)
        // 以後の編集は、写しの時点の行を基準にして追跡する（基準のバイト列は保存の結果で決まる）
        if let current = preservation {
            preservation = LinePreservation(base: current.base, lineCount: lineIndex.lineCount)
        }
        return snapshot
    }

    /// 写しから作ったバイト列を書けたことを知らせる。指紋を記録し直し、書いたバイト列を新しい基準にする
    /// （写しの時点の全行が触れていない状態になる。写しの後に触れた行は触れたまま）。
    /// 写しを取ったときの変更の回数を保存時点にする。写しの後に変わっていれば、未保存のまま残る。
    ///
    /// - Parameters:
    ///   - writtenContents: `snapshot.encode()` が返したバイト列（書いたもの）
    ///   - stamp: 書いた後にホストが返したスタンプ
    public func saveDidSucceed(_ snapshot: TextSaveSnapshot, writtenContents: Data, stamp: FileStamp) {
        guard let pending = pendingSave, pending.id == snapshot.id else {
            preconditionFailure("取った写しと違う保存の結果が知らされた")
        }
        pendingSave = nil
        diskFingerprint = DiskFingerprint(contents: writtenContents, stamp: stamp)
        preservation?.base = writtenContents
        savedPointAwaitingGroupClose = nil
        if snapshot.includesOpenGroupEdits {
            recordSavedPointOfOpenGroup(snapshot)
        } else {
            // 書いている間に写しの時点のグループが積み替わっていれば、回数が同じでも書いた内容には戻れない
            savedChangeCount = pending.snapshotPointReplaced ? nil : snapshot.changeCount
            // 写しの後の変化は、回数に入っていても入っていなくても未保存。回数に入っていれば回数で、
            // まだ入っていなければ（グループが閉じる前、まとめている入力）この印で未保存になる
            hasUncountedEdits = contentRevision != snapshot.contentRevision
        }
        updateHasUnsavedChanges()
    }

    /// 開いている最上位のグループの中の変化を含む写しを書けた。書いた内容は、そのグループが閉じた後の回数に当たる
    private func recordSavedPointOfOpenGroup(_ snapshot: TextSaveSnapshot) {
        let closedCount = snapshot.changeCount + 1
        if undoManager.groupingLevel > 0, changeCount == snapshot.changeCount {
            // まだ閉じていない。閉じたときに、その後の変化がなければ保存時点にする（それまでは未保存）
            savedChangeCount = nil
            savedPointAwaitingGroupClose = (closedCount, snapshot.contentRevision)
        } else if undoManager.groupingLevel == 0, changeCount == closedCount, contentRevision == snapshot.contentRevision {
            // 書いている間に閉じ、その後の変化がない
            savedChangeCount = changeCount
            hasUncountedEdits = false
        } else {
            // 写しの後に変化があった。書いた時点にはもう戻れない（保存するまで未保存）
            savedChangeCount = nil
        }
    }

    /// 写しから作ったバイト列を書かなかった（表せない文字があった、キャンセルした）か、書けなかったことを知らせる。
    /// 追跡を写しの前の基準に戻す（写しの後の編集は保つ）。
    public func saveDidFail(_ snapshot: TextSaveSnapshot) {
        guard let pending = pendingSave, pending.id == snapshot.id else {
            preconditionFailure("取った写しと違う保存の結果が知らされた")
        }
        pendingSave = nil
        guard let previous = pending.previousPreservation, var current = preservation else { return }
        current.sources = current.sources.map { $0 >= 0 ? previous.sources[Int($0)] : LinePreservation.touched }
        current.base = previous.base
        preservation = current
    }

    /// 保存の形式を変える（表せない文字があったときの「UTF-8 で保存」）。以後は全体を新しい形式で符号化し、
    /// 行の追跡をやめる。ディスクの形式と違うので、保存が成功するまで未保存にする（保存時点には戻れない）。
    ///
    /// - Precondition: 保存の途中（写しを取ってから結果を知らせるまで）でないこと
    public func changeFormat(to format: TextFormat) {
        precondition(pendingSave == nil, "保存の途中で形式を変えた")
        self.format = format
        roundTripsExactly = true
        preservation = nil
        savedChangeCount = nil
        savedPointAwaitingGroupClose = nil
        updateHasUnsavedChanges()
    }

    /// ディスクの内容を読み込み直した後で、形式、指紋、行頭の表、行の追跡を読み込んだ内容で初期化する（T13）。
    /// バッファは先に `decoded.text` にしておく（アンドゥできる編集として置き換えてよい。その場合は、置き換えの
    /// アンドゥのグループを閉じてから呼ぶ）。今の変更の回数を保存時点にし、未保存でなくなる。
    ///
    /// - Precondition: バッファの本文が `decoded.text` と同じで、保存の途中でないこと
    public func resetToDisk(decoded: DecodedText, diskFingerprint: DiskFingerprint) {
        precondition(pendingSave == nil, "保存の途中で読み込み直した")
        precondition(buffer.length == decoded.lineIndex.utf16Length, "バッファの長さが読み込んだ内容と違う")
        format = decoded.format
        roundTripsExactly = decoded.roundTripsExactly
        indentation = decoded.indentation
        self.diskFingerprint = diskFingerprint
        lineIndex = decoded.lineIndex
        preservation = Self.preservation(for: decoded)
        savedChangeCount = changeCount
        savedPointAwaitingGroupClose = nil
        hasUncountedEdits = false
        updateHasUnsavedChanges()
    }

    // MARK: - ディスクの内容での置き換え（T13。設計書 8.1）

    /// 本文をディスクの内容にし、その時点を保存時点にする（読み直しと「ディスクの内容を読み込む」）。
    ///
    /// 差の範囲（`replacement`）の置き換えを 1 つのアンドゥのグループとして積んでから、`resetToDisk` を呼ぶ。
    /// アンドゥすると置き換える前の本文に戻り、未保存になる。`replacement` が nil（本文が同じで、形式だけが違う）なら、
    /// 置き換えずに `resetToDisk` だけを呼ぶ。
    ///
    /// - Parameters:
    ///   - replacement: 今の本文から `decoded.text` への差（`TextReplacement.between`）
    ///   - onUndoOrRedo: 置き換えのアンドゥ・リドゥのたびに呼ぶ（プレビューの固定など）
    /// - Precondition: 保存の途中でなく、差を当てた後の本文が `decoded.text` と同じ長さであること
    func replaceWithDiskContents(
        _ replacement: TextReplacement?,
        decoded: DecodedText,
        diskFingerprint: DiskFingerprint,
        onUndoOrRedo: (@MainActor () -> Void)? = nil
    ) {
        precondition(pendingSave == nil, "保存の途中で読み込み直した")
        guard let replacement else {
            resetToDisk(decoded: decoded, diskFingerprint: diskFingerprint)
            return
        }
        // 続けて入力した文字のまとめを切り、置き換えを独立したアンドゥの単位にする
        buffer.breakUndoCoalescing()
        // イベントでまとめる設定のままグループを開くと、UndoManager は外側にイベントのグループを開き、実行ループが
        // 閉じるまで最上位のグループが閉じない（その間は未保存に見え、同じイベントの別の編集と 1 つになる）。
        // グループが開いていなければ、置き換えの間だけ切る
        let groupsByEvent = undoManager.groupsByEvent
        if undoManager.groupingLevel == 0 {
            undoManager.groupsByEvent = false
        }
        undoManager.beginUndoGrouping()
        replaceUndoably(replacement.range, with: replacement.string, onUndoOrRedo: onUndoOrRedo)
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = groupsByEvent
        resetToDisk(decoded: decoded, diskFingerprint: diskFingerprint)
        if undoManager.groupingLevel > 0 {
            // 外側のグループ（イベントのグループ）の中で呼ばれた。外側が閉じたときの +1 が置き換えた後の時点に当たる
            savedChangeCount = nil
            savedPointAwaitingGroupClose = (changeCount + 1, contentRevision)
            updateHasUnsavedChanges()
        }
    }

    /// 逆の置き換えをアンドゥに積んでから置き換える。アンドゥの中で呼ばれると、逆の置き換えはリドゥに積まれる
    private func replaceUndoably(_ range: Range<Int>, with string: String, onUndoOrRedo: (@MainActor () -> Void)?) {
        let original = buffer.substring(in: range)
        let replacedRange = range.lowerBound..<(range.lowerBound + string.utf16.count)
        undoManager.registerUndo(withTarget: self) { document in
            document.replaceUndoably(replacedRange, with: original, onUndoOrRedo: onUndoOrRedo)
            onUndoOrRedo?()
        }
        buffer.replaceCharactersKeepingView(in: range, with: string)
    }

    /// 保存時点に戻れないようにする（「自分の変更を保持」の後。本文がディスクと違うので、保存するまで未保存にする）
    func discardSavedPoint() {
        savedChangeCount = nil
        savedPointAwaitingGroupClose = nil
        updateHasUnsavedChanges()
    }
}
