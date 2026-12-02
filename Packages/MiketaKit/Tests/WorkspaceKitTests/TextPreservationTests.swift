import Foundation
import Testing
import WorkspaceKit

/// 往復できない文書で、編集で触れていない行のバイト列を保存で変えないこと（仕様 ED-05、設計書 8.1）。
/// 「元のまま」と「現在の変換」の違いは、OS の CP932 が IBM 拡張文字 0xFBFC（髙）を 0xEEE0 に書き戻すことで見分ける。
@MainActor
struct TextPreservationTests {
    static let stamp = FileStamp(modificationSeconds: 1, modificationNanoseconds: 0, size: 0)

    static func open(_ bytes: [UInt8]) async throws -> (TextDocument, FakeTextBuffer) {
        let decoded = try await TextTestSupport.decodeText(bytes)
        let buffer = FakeTextBuffer(decoded.text)
        let document = TextDocument(
            decoded: decoded,
            diskFingerprint: DiskFingerprint(contents: Data(bytes), stamp: stamp),
            buffer: buffer
        )
        buffer.document = document
        return (document, buffer)
    }

    /// 写しを取って符号化し、結果を知らせずに終える（失敗として戻す）
    static func encodeWithoutSaving(_ document: TextDocument) async throws -> TextEncodingResult {
        let snapshot = document.makeSaveSnapshot()
        let result = try await snapshot.encode()
        document.saveDidFail(snapshot)
        return result
    }

    static func encodedBytes(_ document: TextDocument, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [UInt8] {
        let result = try await encodeWithoutSaving(document)
        guard case .encoded(let data) = result else {
            Issue.record("符号化できなかった: \(result)", sourceLocation: sourceLocation)
            throw TextTestSupport.NotEncoded()
        }
        return Array(data)
    }

    /// 写しを取って符号化し、書けたことにする
    static func save(_ document: TextDocument) async throws -> [UInt8] {
        let snapshot = document.makeSaveSnapshot()
        guard case .encoded(let data) = try await snapshot.encode() else {
            document.saveDidFail(snapshot)
            throw TextTestSupport.NotEncoded()
        }
        document.saveDidSucceed(snapshot, writtenContents: data, stamp: stamp)
        return Array(data)
    }

    static func shiftJIS(_ text: String) -> [UInt8] {
        Array(text.data(using: .shiftJIS)!)
    }

    // MARK: - Windows で書かれた Shift_JIS

    /// IBM 拡張文字（髙 0xFBFC、﨑 0xFAB1）、NEC 特殊文字の重複（∵ 0x879A）、NEC 選定 IBM 拡張文字（￢ 0xEEF9）を含む行が複数ある
    static let windowsShiftJIS: [[UInt8]] = [
        [0xFB, 0xFC, 0x8B, 0xB4, 0x0D, 0x0A],          // 髙橋 CRLF
        [0xFA, 0xB1, 0x87, 0x9A, 0x0D, 0x0A],          // 﨑∵ CRLF
        [0x61, 0x62, 0x63, 0x0D, 0x0A],                // abc CRLF
        [0xEE, 0xF9, 0xFB, 0xFC, 0x0D, 0x0A],          // ￢髙 CRLF
        [0xFA, 0xB1, 0x0D, 0x0A],                      // 﨑 CRLF
        [0x87, 0x9A, 0xFB, 0xFC],                      // ∵髙（末尾の改行なし）
    ]

    @Test func untouchedLinesKeepOriginalBytes() async throws {
        let (document, buffer) = try await Self.open(Self.windowsShiftJIS.flatMap { $0 })
        #expect(document.format == TextFormat(encoding: .shiftJIS))
        #expect(!document.roundTripsExactly)
        // 何も編集しなければ元のバイト列のまま
        #expect(try await Self.encodedBytes(document) == Self.windowsShiftJIS.flatMap { $0 })

        // 「abc」の行を編集する
        buffer.replaceCharacters(in: document.lineIndex.range(ofLine: 2), with: "髙xyz")
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .shiftJIS)
        #expect(lines.count == Self.windowsShiftJIS.count)
        for line in [0, 1, 3, 4, 5] {
            #expect(lines[line] == Self.windowsShiftJIS[line], "\(line) 行目")
        }
        // 触れた行は現在の変換（髙は 0xEEE0）
        #expect(lines[2] == [0xEE, 0xE0, 0x78, 0x79, 0x7A, 0x0D, 0x0A])
    }

    @Test func touchedLineWithDuplicatesUsesCurrentConversion() async throws {
        let (document, buffer) = try await Self.open(Self.windowsShiftJIS.flatMap { $0 })
        // 﨑∵ の行の末尾に文字を足す。その行だけが OS の変換（﨑 0xED95、∵ 0x81E6）になる
        buffer.replaceCharacters(in: document.lineIndex.range(ofLine: 1).upperBound..<document.lineIndex.range(ofLine: 1).upperBound, with: "!")
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .shiftJIS)
        #expect(lines[1] == [0xED, 0x95, 0x81, 0xE6, 0x21, 0x0D, 0x0A])
        for line in [0, 2, 3, 4, 5] {
            #expect(lines[line] == Self.windowsShiftJIS[line], "\(line) 行目")
        }
    }

    @Test func mixedLineEndingsWithoutTrailingNewline() async throws {
        let bytes: [[UInt8]] = [
            [0xFB, 0xFC, 0x0D],               // 髙 CR
            [0x61, 0x0A],                     // a LF
            [0xFA, 0xB1, 0x0D, 0x0A],         // 﨑 CRLF
            [0x62, 0x0D],                     // b CR
            [0x87, 0x9A],                     // ∵（末尾の改行なし）
        ]
        let (document, buffer) = try await Self.open(bytes.flatMap { $0 })
        #expect(document.lineEndingStatistics.isMixed)
        buffer.replaceCharacters(in: document.lineIndex.range(ofLine: 3), with: "c")
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .shiftJIS)
        #expect(lines == [bytes[0], bytes[1], bytes[2], [0x63, 0x0D], bytes[4]])
    }

    // MARK: - EUC-JP

    @Test func eucJPKeepsUntouchedLinesAndReportsOnlyTouchedLines() async throws {
        // 0xADA1 は OS の EUC-JP で U+3230 に読めるが書き戻せない。0xFCCB を含むので Shift_JIS では読めない
        let bytes: [[UInt8]] = [
            [0xC6, 0xFC, 0xCB, 0xDC, 0x0A],   // 日本 LF
            [0xAD, 0xA1, 0x0A],               // U+3230 LF
            [0x61, 0x62, 0x63],               // abc
        ]
        let (document, buffer) = try await Self.open(bytes.flatMap { $0 })
        #expect(document.format == TextFormat(encoding: .eucJP))
        #expect(!document.roundTripsExactly)
        // 触れていない行の文字は、表せなくても元のバイト列で書ける
        buffer.replaceCharacters(in: document.lineIndex.range(ofLine: 2), with: "あ")
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .eucJP)
        #expect(lines == [bytes[0], bytes[1], [0xA4, 0xA2]])

        // 表せない文字の行（位置 3）の行頭に挿入して触れると、その文字が表せない文字として報告される（文書全体での範囲）
        buffer.replaceCharacters(in: 3..<3, with: "x")
        let touchedResult = try await Self.encodeWithoutSaving(document)
        #expect(touchedResult == .unrepresentable([4..<5]))
    }

    @Test func unrepresentableRangesAreInDocumentCoordinates() async throws {
        let (document, buffer) = try await Self.open(Self.windowsShiftJIS.flatMap { $0 })
        let lineStart = document.lineIndex.lineStart(3)
        buffer.replaceCharacters(in: (lineStart + 1)..<(lineStart + 1), with: "😀")
        #expect(try await Self.encodeWithoutSaving(document) == .unrepresentable([(lineStart + 1)..<(lineStart + 3)]))
    }

    // MARK: - どの行が「触れた行」になるかの境界

    /// 髙a CRLF / 髙b CR / 髙c LF / 髙d。UTF-16 の位置: 0 行目 0..<4、1 行目 4..<7、2 行目 7..<10、3 行目 10..<12
    static let boundaryLines: [[UInt8]] = [
        [0xFB, 0xFC, 0x61, 0x0D, 0x0A],
        [0xFB, 0xFC, 0x62, 0x0D],
        [0xFB, 0xFC, 0x63, 0x0A],
        [0xFB, 0xFC, 0x64],
    ]

    enum Expected: Sendable, CustomStringConvertible {
        /// 元の n 行目のバイト列のまま
        case original(Int)
        /// 現在の行の文字列を変換したもの
        case converted
        var description: String {
            switch self {
            case .original(let line): "元の \(line) 行目"
            case .converted: "変換"
            }
        }
    }

    @Test(arguments: [
        ("行の結合（CRLF の削除）", 2..<4, "", [Expected.converted, .original(2), .original(3)]),
        ("行の分割", 5..<5, "\n", [.original(0), .converted, .converted, .original(2), .original(3)]),
        ("行頭への挿入", 7..<7, "x", [.original(0), .original(1), .converted, .original(3)]),
        ("行末（改行の前）への挿入", 9..<9, "x", [.original(0), .original(1), .converted, .original(3)]),
        ("行頭への行の挿入", 7..<7, "new\n", [.original(0), .original(1), .converted, .original(2), .original(3)]),
        ("最後の行の前への行の挿入", 10..<10, "new\n", [.original(0), .original(1), .original(2), .converted, .original(3)]),
        ("CR と LF の間への挿入", 3..<3, "x", [.converted, .converted, .original(1), .original(2), .original(3)]),
        ("CR の直後への LF の挿入で CRLF になる", 7..<7, "\n", [.original(0), .converted, .original(2), .original(3)]),
        ("CR の直後への CR の挿入", 7..<7, "\r", [.original(0), .original(1), .converted, .original(2), .original(3)]),
        ("CRLF の LF の削除", 3..<4, "", [.converted, .original(1), .original(2), .original(3)]),
        ("行全体の削除", 4..<7, "", [.original(0), .original(2), .original(3)]),
        ("文書の末尾への追加", 12..<12, "x", [.original(0), .original(1), .original(2), .converted]),
        ("全体の置き換え", 0..<12, "髙", [.converted]),
    ] as [(String, Range<Int>, String, [Expected])])
    func touchedLineBoundaries(name: String, range: Range<Int>, inserted: String, expected: [Expected]) async throws {
        let (document, buffer) = try await Self.open(Self.boundaryLines.flatMap { $0 })
        buffer.replaceCharacters(in: range, with: inserted)
        #expect(document.lineIndex.lineCount == expected.count, "\(name)")
        let text = buffer.string
        let expectedBytes = expected.indices.flatMap { line -> [UInt8] in
            switch expected[line] {
            case .original(let original):
                return Self.boundaryLines[original]
            case .converted:
                let range = document.lineIndex.rangeIncludingLineEnding(ofLine: line)
                return Self.shiftJIS(String(decoding: Array(text.utf16)[range], as: UTF16.self))
            }
        }
        #expect(try await Self.encodedBytes(document) == expectedBytes, "\(name)")
    }

    // MARK: - 保存の後

    @Test func savedBytesBecomeNewBaseline() async throws {
        let (document, buffer) = try await Self.open(Self.boundaryLines.flatMap { $0 })
        // 2 行目を編集して保存する
        buffer.replaceCharacters(in: 7..<7, with: "x")
        let written = try await Self.save(document)
        #expect(document.diskFingerprint == DiskFingerprint(contents: Data(written), stamp: Self.stamp))
        let writtenLines = TextTestSupport.byteLines(written, encoding: .shiftJIS)
        #expect(writtenLines[2] == [0x78, 0xEE, 0xE0, 0x63, 0x0A])

        // 保存の後に 0 行目を編集しても、ほかの行は書いた内容（と元のバイト列）のまま
        buffer.replaceCharacters(in: 2..<2, with: "y")
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .shiftJIS)
        #expect(lines == [[0xEE, 0xE0, 0x61, 0x79, 0x0D, 0x0A], Self.boundaryLines[1], writtenLines[2], Self.boundaryLines[3]])
    }

    @Test func editsDuringSaveAreKept() async throws {
        let (document, buffer) = try await Self.open(Self.boundaryLines.flatMap { $0 })
        buffer.replaceCharacters(in: 7..<7, with: "x")
        let snapshot = document.makeSaveSnapshot()
        // 写しの後、結果を知らせる前に 0 行目を編集する
        buffer.replaceCharacters(in: 0..<0, with: "z")
        guard case .encoded(let written) = try await snapshot.encode() else { throw TextTestSupport.NotEncoded() }
        document.saveDidSucceed(snapshot, writtenContents: written, stamp: Self.stamp)

        let writtenLines = TextTestSupport.byteLines(Array(written), encoding: .shiftJIS)
        #expect(writtenLines[0] == Self.boundaryLines[0])   // 写しには 0 行目の編集が入っていない
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .shiftJIS)
        #expect(lines == [Self.shiftJIS("z髙a\r\n"), Self.boundaryLines[1], writtenLines[2], Self.boundaryLines[3]])
    }

    @Test func failedSaveRestoresPreviousBaseline() async throws {
        let (document, buffer) = try await Self.open(Self.boundaryLines.flatMap { $0 })
        buffer.replaceCharacters(in: 7..<7, with: "x")
        let snapshot = document.makeSaveSnapshot()
        buffer.replaceCharacters(in: 11..<11, with: "w\n")   // 写しの後の編集（行が増える）
        document.saveDidFail(snapshot)
        let lines = TextTestSupport.byteLines(try await Self.encodedBytes(document), encoding: .shiftJIS)
        #expect(lines == [
            Self.boundaryLines[0], Self.boundaryLines[1], Self.shiftJIS("x髙c\n"), Self.shiftJIS("w\n"), Self.boundaryLines[3],
        ])
    }

    @Test func saveAsUTF8EncodesWholeDocument() async throws {
        let (document, buffer) = try await Self.open(Self.windowsShiftJIS.flatMap { $0 })
        buffer.replaceCharacters(in: 0..<0, with: "😀")
        guard case .unrepresentable = try await Self.encodeWithoutSaving(document) else {
            Issue.record("表せない文字が報告されなかった")
            return
        }
        document.changeFormat(to: .utf8)
        #expect(document.format == .utf8)
        #expect(document.roundTripsExactly)
        #expect(try await Self.encodedBytes(document) == Array(buffer.string.utf8))
    }

    @Test func resetToDiskReinitializesTracking() async throws {
        let (document, buffer) = try await Self.open(Self.boundaryLines.flatMap { $0 })
        buffer.replaceCharacters(in: 0..<12, with: "local edit")
        // 外部で書き換えられた内容を読み込み直す
        let disk: [UInt8] = [0xFA, 0xB1, 0x0A, 0x87, 0x9A]
        let decoded = try await TextTestSupport.decodeText(disk)
        buffer.replaceCharacters(in: 0..<buffer.length, with: decoded.text)
        document.resetToDisk(decoded: decoded, diskFingerprint: DiskFingerprint(contents: Data(disk), stamp: Self.stamp))
        #expect(document.diskFingerprint.contentHash == ContentHash(of: Data(disk)))
        #expect(try await Self.encodedBytes(document) == disk)
        buffer.replaceCharacters(in: 3..<3, with: "!")
        #expect(try await Self.encodedBytes(document) == [0xFA, 0xB1, 0x0A, 0x81, 0xE6, 0x21])
    }

    // MARK: - 速い経路

    @Test(arguments: [
        ("UTF-8", Array("a\nいろは\r\nc".utf8)),
        ("BOM 付き UTF-8", [0xEF, 0xBB, 0xBF] + Array("a\r\nb".utf8)),
        ("BOM 付き UTF-16LE", [0xFF, 0xFE] + TextTestSupport.utf16LE("日本\r\nx\n")),
        ("往復できる Shift_JIS", [0x82, 0xA0, 0x0D, 0x0A, 0x81, 0x60, 0x87, 0x40]),
    ] as [(String, [UInt8])])
    func roundTrippingDocumentEncodesWholeText(name: String, bytes: [UInt8]) async throws {
        let (document, buffer) = try await Self.open(bytes)
        #expect(document.roundTripsExactly, "\(name)")
        #expect(try await Self.encodedBytes(document) == bytes, "\(name)")
        buffer.replaceCharacters(in: 1..<1, with: "あ\r\n")
        let expected = try await document.format.encode(buffer.string)
        #expect(try await Self.encodeWithoutSaving(document) == expected, "\(name)")
    }

    // MARK: - 性質

    /// 種を固定した乱数の編集列で、単純な参照実装（行の配列と、元のバイト列を持つかの印）と保存のバイト列が一致する。
    /// 参照実装は、編集の前後で先頭から（編集範囲より前で終わる行）と末尾から（編集範囲より後から始まる行）、
    /// 同じ文字列の行が同じ位置に残る限り元のバイト列を引き継ぎ、それ以外の行は変換する。
    @Test(arguments: [11, 12, 13, 2026] as [UInt64])
    func randomEditsMatchReference(seed: UInt64) async throws {
        var random = SeededRandomNumberGenerator(seed: seed)
        let bytePieces: [[UInt8]] = [[0x61], [0x0D], [0x0A], [0x0D, 0x0A], [0x82, 0xA0], [0xFB, 0xFC], [0x87, 0x9A], [0xFA, 0x5B]]
        let textPieces = ["a", "\r", "\n", "\r\n", "あ", "髙", "∵", "b"]

        var initial: [UInt8] = [0xFB, 0xFC]   // 往復できない文書にする
        for _ in 0..<40 { initial += bytePieces.randomElement(using: &random)! }
        let (document, buffer) = try await Self.open(initial)
        #expect(!document.roundTripsExactly)
        var reference = ReferenceDocument(bytes: initial, text: buffer.string)

        for step in 0..<400 {
            let length = buffer.length
            let lower = Int.random(in: 0...length, using: &random)
            let upper = Int.random(in: lower...min(length, lower + 5), using: &random)
            let inserted = (0..<Int.random(in: 0...3, using: &random)).map { _ in textPieces.randomElement(using: &random)! }.joined()
            buffer.replaceCharacters(in: lower..<upper, with: inserted)
            reference.replace(lower..<upper, with: inserted)

            let ours: [UInt8]
            if step % 37 == 36 {
                ours = try await Self.save(document)
                #expect(ours == reference.encoded(), "種 \(seed) の \(step) 回目（保存）")
                reference.didSave(ours)
            } else {
                ours = try await Self.encodedBytes(document)
            }
            guard ours == reference.encoded() else {
                Issue.record("種 \(seed) の \(step) 回目の編集で食い違った")
                return
            }
        }
    }
}

/// 参照実装: 行ごとに文字列（改行を含む）と、元のバイト列（触れていなければ）を持つ。
struct ReferenceDocument {
    var lines: [(units: [UInt16], bytes: [UInt8]?)]

    init(bytes: [UInt8], text: String) {
        let byteLines = TextTestSupport.byteLines(bytes, encoding: .shiftJIS)
        let textLines = Self.split(Array(text.utf16))
        precondition(byteLines.count == textLines.count)
        lines = zip(textLines, byteLines).map { ($0, $1) }
    }

    static func split(_ units: [UInt16]) -> [[UInt16]] {
        var result: [[UInt16]] = []
        var start = 0
        var index = 0
        while index < units.count {
            let unit = units[index]
            index += 1
            if unit == 0x0D, index < units.count, units[index] == 0x0A { index += 1 }
            if unit == 0x0D || unit == 0x0A {
                result.append(Array(units[start..<index]))
                start = index
            }
        }
        result.append(Array(units[start...]))
        return result
    }

    mutating func replace(_ range: Range<Int>, with inserted: String) {
        var starts: [Int] = []
        var offset = 0
        for line in lines {
            starts.append(offset)
            offset += line.units.count
        }
        var text = lines.flatMap(\.units)
        let insertedUnits = Array(inserted.utf16)
        text.replaceSubrange(range, with: insertedUnits)
        let delta = insertedUnits.count - range.count
        let newLines = Self.split(text)
        var newStarts: [Int] = []
        offset = 0
        for line in newLines {
            newStarts.append(offset)
            offset += line.count
        }

        var bytes = [[UInt8]?](repeating: nil, count: newLines.count)
        // 先頭から: 編集範囲より前で終わり、同じ位置に同じ文字列の行がある
        var prefix = 0
        while prefix < lines.count, prefix < newLines.count,
              starts[prefix] + lines[prefix].units.count <= range.lowerBound,
              lines[prefix].units == newLines[prefix] {
            bytes[prefix] = lines[prefix].bytes
            prefix += 1
        }
        // 末尾から: 編集範囲より後から始まり、ずれた位置に同じ文字列の行がある
        var old = lines.count - 1
        var new = newLines.count - 1
        while old >= prefix, new >= prefix, starts[old] >= range.upperBound,
              newStarts[new] == starts[old] + delta, lines[old].units == newLines[new] {
            bytes[new] = lines[old].bytes
            old -= 1
            new -= 1
        }
        lines = zip(newLines, bytes).map { ($0, $1) }
    }

    func encoded() -> [UInt8] {
        lines.flatMap { line in
            line.bytes ?? Array(String(decoding: line.units, as: UTF16.self).data(using: .shiftJIS)!)
        }
    }

    mutating func didSave(_ written: [UInt8]) {
        let byteLines = TextTestSupport.byteLines(written, encoding: .shiftJIS)
        precondition(byteLines.count == lines.count)
        lines = zip(lines, byteLines).map { ($0.units, $1) }
    }
}
