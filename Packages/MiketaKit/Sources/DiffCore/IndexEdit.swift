/// 選んだハンクや行から、ステージ・アンステージ・破棄の後の内容を組み立てる（設計書 5.3、8.2、仕様 DF-15）。
///
/// 旧側に選んだ変更の行だけを当てた内容を、行のバイト列をつないで作る。パッチは使わない。git には触れない。
public enum IndexEdit {
    /// 選んだ変更の行（0 始まり）。変更でない行は無視する
    public struct Selection: Sendable, Hashable {
        public var old: Set<Int>
        public var new: Set<Int>

        public init(old: Set<Int> = [], new: Set<Int> = []) {
            self.old = old
            self.new = new
        }

        /// ハンク単位の選択。変更のすべての行を選ぶ
        public init(changes: some Sequence<LineChange>) {
            self.init()
            for change in changes {
                old.formUnion(change.old)
                new.formUnion(change.new)
            }
        }

        /// 差分ビューアで選んだ行。並列でもインラインでも、同じ行を選べば同じ選択になる。
        /// ハンク見出しはハンクのすべての変更を選ぶ。文脈、折りたたみ、ファイル見出しは無視する
        public init(rows: some Sequence<DiffRow>, in diff: LineDiff) {
            self.init()
            for row in rows {
                switch row {
                case .removed(let line): old.insert(line)
                case .added(let line): new.insert(line)
                case .pair(let oldLine, let newLine):
                    if let oldLine { old.insert(oldLine) }
                    if let newLine { new.insert(newLine) }
                case .hunkHeader(let hunk):
                    let changes = Selection(changes: diff.changes[hunk.changes])
                    old.formUnion(changes.old)
                    new.formUnion(changes.new)
                case .fileHeader, .collapsed, .context, .comment:
                    break
                }
            }
        }
    }

    /// 変更の一部の行だけを選んだときの並び（仕様 DF-15、SET-05）
    public enum LineOrder: Sendable, Hashable, CaseIterable {
        /// 既定。旧側と新側の k 番目の行を順に並べる（同じ k では旧側が先）。並列表示の 1 行を選ぶと、その行だけが入れ替わる
        case paired
        /// git gui と同じ。残す行をすべて先に置き、その後に当てる行を置く
        case keptLinesFirst
    }

    /// blob の書き方（設計書 5.3 の 1）
    public enum Origin: Sendable, Hashable {
        /// 作業ツリー側の内容。git の変換を通して書く（`hash-object --path`）
        case workingTree
        /// HEAD とインデックスから作った内容。変換を通さずに書く（`--no-filters`）
        case repository
    }

    /// 新しいインデックスの内容
    public struct Result: Sendable, Hashable {
        public var bytes: [UInt8]
        public var origin: Origin

        public init(bytes: [UInt8], origin: Origin) {
            self.bytes = bytes
            self.origin = origin
        }
    }

    /// ステージ: インデックス（旧側）に、作業ツリー（新側）との差分のうち選んだ行を当てる
    public static func stage(_ diff: FileDiff, selection: Selection, order: LineOrder = .paired) -> Result {
        Result(bytes: apply(diff, order: order) { selection.old.contains($0) } new: { selection.new.contains($0) },
               origin: .workingTree)
    }

    /// アンステージ: HEAD（旧側）とインデックス（新側）の差分のうち、選んだ行をインデックスから元に戻す
    public static func unstage(_ diff: FileDiff, selection: Selection, order: LineOrder = .paired) -> Result {
        Result(bytes: revert(diff, selection: selection, order: order), origin: .repository)
    }

    /// 破棄: インデックス（旧側）と作業ツリー（新側）の差分のうち、選んだ行を作業ツリーから元に戻す
    public static func discard(_ diff: FileDiff, selection: Selection, order: LineOrder = .paired) -> [UInt8] {
        revert(diff, selection: selection, order: order)
    }

    /// 新側から、選んだ行を元に戻した内容
    private static func revert(_ diff: FileDiff, selection: Selection, order: LineOrder) -> [UInt8] {
        switch order {
        case .paired:
            // 選ばなかった変更の行を旧側に当てる
            return apply(diff, order: .paired) { !selection.old.contains($0) } new: { !selection.new.contains($0) }
        case .keptLinesFirst:
            // git gui が逆向きのパッチを当てるのと同じく、両側を入れ替えた差分に選んだ行を当てる
            let reversed = FileDiff(old: diff.new, new: diff.old, lines: LineDiff(
                changes: diff.lines.changes.map { LineChange(old: $0.new, new: $0.old) },
                approximation: diff.lines.approximation))
            return apply(reversed, order: .keptLinesFirst) { selection.new.contains($0) } new: { selection.old.contains($0) }
        }
    }

    /// 旧側に、当てると決めた変更の行だけを当てる
    /// - Parameters:
    ///   - appliesOld: 旧側の変更の行を消すか
    ///   - appliesNew: 新側の変更の行を加えるか
    static func apply(
        _ diff: FileDiff, order: LineOrder, old appliesOld: (Int) -> Bool, new appliesNew: (Int) -> Bool
    ) -> [UInt8] {
        precondition(diff.old.unit == diff.new.unit, "両側の改行の単位が違う")
        var writer = LineWriter(old: diff.old, new: diff.new)
        var position = 0
        for change in diff.lines.changes {
            for line in position..<change.old.lowerBound { writer.append(line, of: diff.old) }
            switch order {
            case .paired:
                for offset in 0..<max(change.old.count, change.new.count) {
                    let oldLine = change.old.lowerBound + offset
                    if offset < change.old.count, !appliesOld(oldLine) { writer.append(oldLine, of: diff.old) }
                    let newLine = change.new.lowerBound + offset
                    if offset < change.new.count, appliesNew(newLine) { writer.append(newLine, of: diff.new) }
                }
            case .keptLinesFirst:
                for line in change.old where !appliesOld(line) { writer.append(line, of: diff.old) }
                for line in change.new where appliesNew(line) { writer.append(line, of: diff.new) }
            }
            position = change.old.upperBound
        }
        for line in position..<diff.old.lineCount { writer.append(line, of: diff.old) }
        return writer.bytes
    }

    /// 行のバイト列をつなぐ。改行で終わらない行の後に行を続けるときは、間に改行を入れる
    private struct LineWriter {
        var bytes: [UInt8] = []
        /// 最後に出した行が改行で終わるか
        var endsWithLineBreak = true
        /// 最後に出した改行
        var lastLineBreak: ArraySlice<UInt8>?
        let fallbackLineBreak: ArraySlice<UInt8>

        init(old: DiffText, new: DiffText) {
            bytes.reserveCapacity(max(old.bytes.count, new.bytes.count))
            fallbackLineBreak = new.firstLineBreak ?? old.firstLineBreak ?? old.unit.lineFeed
        }

        mutating func append(_ line: Int, of text: DiffText) {
            if !endsWithLineBreak {
                bytes.append(contentsOf: lastLineBreak ?? fallbackLineBreak)
            }
            bytes.append(contentsOf: text.bytes(ofLine: line))
            if let lineBreak = text.lineBreak(ofLine: line) {
                endsWithLineBreak = true
                lastLineBreak = lineBreak
            } else {
                endsWithLineBreak = false
            }
        }
    }
}

extension DiffText.LineBreakUnit {
    /// LF のバイト列
    var lineFeed: ArraySlice<UInt8> {
        switch self {
        case .byte: [0x0A]
        case .utf16LittleEndian: [0x0A, 0x00]
        case .utf16BigEndian: [0x00, 0x0A]
        }
    }
}

extension DiffText {
    /// 行の終わりの改行のバイト列（LF、CRLF、CR）。改行で終わらない行は nil
    func lineBreak(ofLine line: Int) -> ArraySlice<UInt8>? {
        let range = byteRange(ofLine: line)
        let width = unit == .byte ? 1 : 2
        func value(at offset: Int) -> UInt16? {
            guard offset >= range.lowerBound, offset + width <= range.upperBound else { return nil }
            return switch unit {
            case .byte: UInt16(bytes[offset])
            case .utf16LittleEndian: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
            case .utf16BigEndian: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            }
        }
        // UTF-16 で奇数個のバイトで終わる行は、改行で終わらない
        if width == 2, !(range.upperBound - range.lowerBound).isMultiple(of: 2) { return nil }
        let last = range.upperBound - width
        switch value(at: last) {
        case 0x0A:
            if value(at: last - width) == 0x0D { return bytes[(last - width)..<range.upperBound] }
            return bytes[last..<range.upperBound]
        case 0x0D:
            return bytes[last..<range.upperBound]
        default:
            return nil
        }
    }

    /// 最初の行の改行
    var firstLineBreak: ArraySlice<UInt8>? {
        lineCount > 0 ? lineBreak(ofLine: 0) : nil
    }
}
