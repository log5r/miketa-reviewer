/// エディタのガターの変更マーカー（仕様 ED-07。設計書 8.1 の「ガターの変更マーカー」）。
///
/// 旧側を HEAD、新側をエディタのバッファにした行差分（`LineDiff`）の変更 1 つが、印 1 つになる。
/// 行番号は新側の 0 始まりで、エディタの行（`LineIndex`）と同じ数え方である（どちらも LF、CRLF、CR で分ける）。
public struct ChangeMarker: Sendable, Hashable {
    /// 印の種類。ガターでは形でも区別する
    public enum Kind: Sendable, Hashable, CaseIterable {
        /// 新側にだけある行
        case added
        /// 両側の行が入れ替わった
        case modified
        /// 旧側にだけある行。新側の行の間（境界）に印を付ける
        case deleted
    }

    public var kind: Kind
    /// 印を付ける新側の行。削除では空の範囲で、`lines.lowerBound` の行の前（その行の上端）が境界になる。
    /// 境界が新側の行の数と同じなら、最後の行の後（ファイルの末尾）である
    public var lines: Range<Int>
    /// `LineDiff.changes` での番号
    public var change: Int

    public init(kind: Kind, lines: Range<Int>, change: Int) {
        self.kind = kind
        self.lines = lines
        self.change = change
    }
}

/// 行差分から変更マーカーを作り、行から引く（設計書 8.1）
public enum ChangeMarkers {
    /// 変更ごとの印。`LineDiff.changes` と同じ順（新側の行の順）に並ぶ。
    /// 両側が空の変更（ないはずのもの）は印にしない
    public static func markers(for diff: LineDiff) -> [ChangeMarker] {
        var markers: [ChangeMarker] = []
        markers.reserveCapacity(diff.changes.count)
        for (index, change) in diff.changes.enumerated() {
            let kind: ChangeMarker.Kind
            switch (change.old.isEmpty, change.new.isEmpty) {
            case (true, true): continue
            case (true, false): kind = .added
            case (false, true): kind = .deleted
            case (false, false): kind = .modified
            }
            markers.append(ChangeMarker(kind: kind, lines: change.new, change: index))
        }
        return markers
    }

    /// 行 `line` の印（クリックとメニューの対象）。追加と変更はその行を含む印。削除の境界は、すぐ下の行と
    /// すぐ上の行の両方に属し、下の行を先に探す。`markers` は `markers(for:)` の順に並んでいること
    public static func marker(atLine line: Int, in markers: [ChangeMarker]) -> ChangeMarker? {
        // 行を含む印か、境界が `line` か `line + 1` の削除。どれも `lines.lowerBound` が `line + 1` 以下
        var index = firstIndex(in: markers) { $0.lines.lowerBound > line + 1 }
        var boundaryBelow: ChangeMarker?
        var boundaryAbove: ChangeMarker?
        while index > 0 {
            index -= 1
            let marker = markers[index]
            if marker.kind == .deleted {
                if marker.lines.lowerBound == line {
                    boundaryBelow = marker
                } else if marker.lines.lowerBound == line + 1 {
                    boundaryAbove = marker
                } else if marker.lines.lowerBound < line {
                    break
                }
            } else if marker.lines.contains(line) {
                return marker
            } else if marker.lines.upperBound <= line {
                break
            }
        }
        return boundaryBelow ?? boundaryAbove
    }

    /// 行の範囲 `lines`（ガターが描く行）に掛かる印。削除は境界が `lines.lowerBound...lines.upperBound + 1` にあるもの
    public static func markers(in lines: ClosedRange<Int>, of markers: [ChangeMarker]) -> ArraySlice<ChangeMarker> {
        // 範囲より前で終わる印を飛ばす。印は行の順に並び重ならないので、終わりの位置でも並んでいる
        let start = firstIndex(in: markers) { marker in
            marker.kind == .deleted ? marker.lines.lowerBound >= lines.lowerBound : marker.lines.upperBound > lines.lowerBound
        }
        let end = firstIndex(in: markers) { $0.lines.lowerBound > lines.upperBound + 1 }
        return markers[start..<max(start, end)]
    }

    /// `predicate` が真になる最初の位置（偽の後に真が続く並びで二分探索する）。なければ `markers.count`
    private static func firstIndex(in markers: [ChangeMarker], where predicate: (ChangeMarker) -> Bool) -> Int {
        var low = 0
        var high = markers.count
        while low < high {
            let middle = (low + high) / 2
            if predicate(markers[middle]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }
}
