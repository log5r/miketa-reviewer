import DiffCore
import Testing

/// ガターの変更マーカー（仕様 ED-07、T50）と、1 つの変更だけの行（ポップオーバー）
struct ChangeMarkersTests {
    /// 「l0」〜「l9」の 10 行
    static let tenLines = (0..<10).map { "l\($0)\n" }

    private func lineDiff(_ old: [String], _ new: [String]) async throws -> LineDiff {
        try await LineDiffer.diff(from: DiffText(lines: old), to: DiffText(lines: new))
    }

    private func fileDiff(_ old: [String], _ new: [String]) async throws -> FileDiff {
        let oldText = DiffText(lines: old), newText = DiffText(lines: new)
        return FileDiff(old: oldText, new: newText, lines: try await LineDiffer.diff(from: oldText, to: newText))
    }

    // MARK: - 印の種類と位置

    /// 追加、変更、削除が、新側の行（削除は境界）に付く
    @Test func kindsAndPositions() async throws {
        var new = Self.tenLines
        new.remove(at: 8)                                  // l8 を削除 → 新側の 7 行目と 8 行目の境界
        new[5] = "changed\n"                               // l5 を変更
        new.insert(contentsOf: ["a\n", "b\n"], at: 2)      // l1 の後に 2 行を追加 → 新側の 2〜3 行目
        let markers = ChangeMarkers.markers(for: try await lineDiff(Self.tenLines, new))
        #expect(markers == [
            ChangeMarker(kind: .added, lines: 2..<4, change: 0),
            ChangeMarker(kind: .modified, lines: 7..<8, change: 1),
            ChangeMarker(kind: .deleted, lines: 10..<10, change: 2),
        ])
    }

    /// 先頭の削除は 0 行目の上の境界、末尾の削除は行の数の位置（最後の行の後）の境界になる
    @Test func deletionsAtStartAndEnd() async throws {
        let new = Array(Self.tenLines[2..<8])
        let markers = ChangeMarkers.markers(for: try await lineDiff(Self.tenLines, new))
        #expect(markers == [
            ChangeMarker(kind: .deleted, lines: 0..<0, change: 0),
            ChangeMarker(kind: .deleted, lines: 6..<6, change: 1),
        ])
        // 境界は、下の行（先頭の削除は 0 行目）と上の行（末尾の削除は最後の行）から引ける
        #expect(ChangeMarkers.marker(atLine: 0, in: markers) == markers[0])
        #expect(ChangeMarkers.marker(atLine: 5, in: markers) == markers[1])
        #expect(ChangeMarkers.marker(atLine: 6, in: markers) == markers[1])
        #expect(ChangeMarkers.marker(atLine: 3, in: markers) == nil)
    }

    /// 全部を消すと、空の新側の 0 行目の境界に 1 つの削除が付く。空から作ると全部が追加になる
    @Test func emptySides() async throws {
        #expect(ChangeMarkers.markers(for: try await lineDiff(Self.tenLines, [])) == [
            ChangeMarker(kind: .deleted, lines: 0..<0, change: 0),
        ])
        #expect(ChangeMarkers.markers(for: try await lineDiff([], Self.tenLines)) == [
            ChangeMarker(kind: .added, lines: 0..<10, change: 0),
        ])
        #expect(ChangeMarkers.markers(for: try await lineDiff(Self.tenLines, Self.tenLines)).isEmpty)
    }

    /// 1 行だけを挟んで隣り合う変更と削除。間の行は削除の境界の両側の行で、削除に属する
    @Test func neighboringChanges() async throws {
        var new = Self.tenLines
        new[3] = "x\n"            // 3 行目を変更
        new.remove(at: 5)         // l5 を削除 → 境界は新側の 5 行目の上（4 行目と 5 行目の間）
        new[5] = "y\n"            // l6（新側の 5 行目）を変更すると、削除と 1 つの変更にまとまる
        let markers = ChangeMarkers.markers(for: try await lineDiff(Self.tenLines, new))
        #expect(markers.map(\.kind) == [.modified, .modified])
        #expect(markers.map(\.lines) == [3..<4, 5..<6])

        // 削除の境界の上と下にそれぞれ変更がある並び: 変更、1 行、削除、1 行、変更
        var spaced = Self.tenLines
        spaced[2] = "x\n"
        spaced.remove(at: 4)      // l4 を削除 → 新側の 3 行目（l3）と 4 行目（l5）の間
        spaced[5] = "y\n"         // l6
        let other = ChangeMarkers.markers(for: try await lineDiff(Self.tenLines, spaced))
        #expect(other == [
            ChangeMarker(kind: .modified, lines: 2..<3, change: 0),
            ChangeMarker(kind: .deleted, lines: 4..<4, change: 1),
            ChangeMarker(kind: .modified, lines: 5..<6, change: 2),
        ])
        #expect(ChangeMarkers.marker(atLine: 2, in: other) == other[0])
        #expect(ChangeMarkers.marker(atLine: 3, in: other) == other[1])   // 境界の上の行
        #expect(ChangeMarkers.marker(atLine: 4, in: other) == other[1])   // 境界の下の行
        #expect(ChangeMarkers.marker(atLine: 5, in: other) == other[2])
        #expect(ChangeMarkers.marker(atLine: 6, in: other) == nil)
    }

    /// 1 行を挟む 2 つの削除の間の行は、その行の上端の境界を先に引く
    @Test func lineBetweenTwoDeletionsPrefersBoundaryAtItsTop() {
        let markers = [
            ChangeMarker(kind: .deleted, lines: 3..<3, change: 0),
            ChangeMarker(kind: .deleted, lines: 4..<4, change: 1),
        ]
        #expect(ChangeMarkers.marker(atLine: 3, in: markers) == markers[0])
        #expect(ChangeMarkers.marker(atLine: 2, in: markers) == markers[0])
        #expect(ChangeMarkers.marker(atLine: 4, in: markers) == markers[1])
    }

    /// 描く行の範囲に掛かる印だけを返す。削除は境界が範囲の上端から下端の 1 つ後まで
    @Test func markersInVisibleLines() {
        let markers = [
            ChangeMarker(kind: .added, lines: 0..<2, change: 0),
            ChangeMarker(kind: .deleted, lines: 4..<4, change: 1),
            ChangeMarker(kind: .modified, lines: 6..<9, change: 2),
            ChangeMarker(kind: .deleted, lines: 12..<12, change: 3),
        ]
        #expect(Array(ChangeMarkers.markers(in: 1...3, of: markers)) == [markers[0], markers[1]])
        #expect(Array(ChangeMarkers.markers(in: 2...3, of: markers)) == [markers[1]])
        #expect(Array(ChangeMarkers.markers(in: 4...5, of: markers)) == [markers[1], markers[2]])
        #expect(Array(ChangeMarkers.markers(in: 8...11, of: markers)) == [markers[2], markers[3]])
        #expect(ChangeMarkers.markers(in: 9...10, of: markers).isEmpty)
        #expect(ChangeMarkers.markers(in: 13...20, of: markers).isEmpty)
    }

    /// 時間切れの近似（全行を 1 つの変更）は、全体が 1 つの変更の印になる
    @Test func approximateDiffIsOneMarker() {
        let diff = LineDiff(changes: [LineChange(old: 0..<5, new: 0..<7)], approximation: .timedOut)
        #expect(ChangeMarkers.markers(for: diff) == [ChangeMarker(kind: .modified, lines: 0..<7, change: 0)])
    }

    // MARK: - 1 つの変更だけの行

    /// 見出しと折りたたみを作らず、文脈は隣の変更の手前で止まる
    @Test func rowsForOneChange() async throws {
        var new = Self.tenLines
        new[2] = "x\n"
        new[4] = "y\n"
        new.insert("z\n", at: 9)
        let diff = try await fileDiff(Self.tenLines, new)
        #expect(diff.lines.changes.count == 3)

        let middle = DiffRowBuilder.rows(forChange: 1, in: diff, layout: .inline, context: 3)
        #expect(middle.rows == [
            .context(old: 3, new: 3),
            .removed(old: 4),
            .added(new: 4),
            .context(old: 5, new: 5),
            .context(old: 6, new: 6),
            .context(old: 7, new: 7),
        ])
        #expect(middle.changeRows == [1..<3])
        #expect(middle.hunks == [DiffHunk(old: 3..<8, new: 3..<8, changes: 1..<2, precedingRegion: nil)])

        let first = DiffRowBuilder.rows(forChange: 0, in: diff, layout: .sideBySide, context: 3)
        #expect(first.rows == [
            .context(old: 0, new: 0),
            .context(old: 1, new: 1),
            .pair(old: 2, new: 2),
            .context(old: 3, new: 3),
        ])

        // 最後の追加。後ろはファイルの末尾まで
        let last = DiffRowBuilder.rows(forChange: 2, in: diff, layout: .inline, context: 2)
        #expect(last.rows == [
            .context(old: 7, new: 7),
            .context(old: 8, new: 8),
            .added(new: 9),
            .context(old: 9, new: 10),
        ])
        #expect(DiffRowBuilder.rows(forChange: 2, in: diff, layout: .inline, context: 0).rows == [.added(new: 9)])
    }
}
