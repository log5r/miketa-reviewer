/// 差分の後処理: 片側だけの変更の位置をずらす（設計書 8.2、仕様 4.4、10.4）。
///
/// 追加だけか削除だけの変更は、同じ行が前後に続く間、位置をずらしても同じ差分を表す（スライダー）。
/// ずらせる範囲は隣の変更に接するところまでで、その中で次の順に位置を選ぶ。
/// 1. 隣の変更に接する位置があれば、そこにして 1 つの変更にまとめる（後ろの変更を優先する）。
/// 2. なければ、上と下の境目の点数の和がもっとも小さい位置にする。同じなら後ろの位置にする。
///
/// 点数の付け方は自前で決めた（git のソースは読んでいない。計画 2 の K14）。
struct ChangeSlider {
    /// 空行でない行を探す範囲
    static let searchLimit = 20

    let old: DiffText
    let new: DiffText
    let lines: InternedLines

    func slide(_ changes: [LineChange], budget: inout DiffBudget) throws -> [LineChange] {
        var queue = changes
        var result: [LineChange] = []
        result.reserveCapacity(changes.count)
        var index = 0
        while index < queue.count {
            var change = queue[index]
            if change.old.isEmpty != change.new.isEmpty {
                let isInsertion = change.old.isEmpty
                let ids = isInsertion ? lines.new : lines.old
                let text = isInsertion ? new : old
                let block = isInsertion ? change.new : change.old
                let previousEnd = result.last.map { isInsertion ? $0.new.upperBound : $0.old.upperBound } ?? 0
                let hasNext = index + 1 < queue.count
                let nextStart = hasNext
                    ? (isInsertion ? queue[index + 1].new.lowerBound : queue[index + 1].old.lowerBound)
                    : ids.count

                var up = 0
                while block.lowerBound - up > previousEnd,
                      ids[block.lowerBound - 1 - up] == ids[block.upperBound - 1 - up] {
                    up += 1
                }
                var down = 0
                while block.upperBound + down < nextStart,
                      ids[block.lowerBound + down] == ids[block.upperBound + down] {
                    down += 1
                }
                try budget.spend(1 + up + down)

                if up > 0 || down > 0 {
                    let shift: Int
                    if hasNext, block.upperBound + down == nextStart {
                        shift = down
                    } else if !result.isEmpty, block.lowerBound - up == previousEnd {
                        shift = -up
                    } else {
                        shift = try bestShift(of: block, in: text, up: up, down: down, budget: &budget)
                    }
                    change = LineChange(
                        old: (change.old.lowerBound + shift)..<(change.old.upperBound + shift),
                        new: (change.new.lowerBound + shift)..<(change.new.upperBound + shift))
                }
            }

            // 接した変更は 1 つにまとめる
            if let last = result.last, last.old.upperBound == change.old.lowerBound,
               last.new.upperBound == change.new.lowerBound {
                result[result.count - 1] = LineChange(
                    old: last.old.lowerBound..<change.old.upperBound, new: last.new.lowerBound..<change.new.upperBound)
            } else if index + 1 < queue.count, change.old.upperBound == queue[index + 1].old.lowerBound,
                      change.new.upperBound == queue[index + 1].new.lowerBound {
                let next = queue[index + 1]
                queue[index + 1] = LineChange(
                    old: change.old.lowerBound..<next.old.upperBound, new: change.new.lowerBound..<next.new.upperBound)
            } else {
                result.append(change)
            }
            index += 1
        }
        return result
    }

    /// 境目の点数の和がもっとも小さいずらし方。同じなら後ろ
    private func bestShift(
        of block: Range<Int>, in text: DiffText, up: Int, down: Int, budget: inout DiffBudget
    ) throws -> Int {
        var best = 0
        var bestScore = Int.max
        for shift in -up...down {
            let score = boundaryScore(at: block.lowerBound + shift, in: text)
                + boundaryScore(at: block.upperBound + shift, in: text)
            if score <= bestScore {
                best = shift
                bestScore = score
            }
            try budget.spend(1 + 4 * Self.searchLimit)
        }
        return best
    }

    /// 行 `boundary - 1` と行 `boundary` の間で切ったときの点数。小さいほどよい
    func boundaryScore(at boundary: Int, in text: DiffText) -> Int {
        if boundary == 0 || boundary == text.lineCount { return 0 }
        let before = text.lineShape(boundary - 1)
        let after = text.lineShape(boundary)
        var score = before.isBlank || after.isBlank ? 0 : 1
        if let previous = nonBlankIndent(in: text, from: boundary - 1, step: -1),
           let next = nonBlankIndent(in: text, from: boundary, step: 1),
           previous != next {
            score += 2
        }
        return score
    }

    /// `start` から `step` の向きに探した、最初の空行でない行のインデント
    private func nonBlankIndent(in text: DiffText, from start: Int, step: Int) -> Int? {
        var line = start
        for _ in 0..<Self.searchLimit {
            guard line >= 0, line < text.lineCount else { return nil }
            let shape = text.lineShape(line)
            if !shape.isBlank { return shape.indent }
            line += step
        }
        return nil
    }
}

/// 行の形（後処理で使う）
struct LineShape: Equatable {
    /// 空白（スペースとタブ）と改行だけの行か
    var isBlank: Bool
    /// 行頭の空白の幅。タブは次の 8 の倍数まで進める
    var indent: Int
}

extension DiffText {
    /// 行の形。UTF-16 のテキストでは 2 バイトの単位で読む
    func lineShape(_ line: Int) -> LineShape {
        let range = byteRange(ofLine: line)
        var indent = 0
        var offset = range.lowerBound
        let step = unit == .byte ? 1 : 2
        while offset + step <= range.upperBound {
            let value: UInt16 = switch unit {
            case .byte: UInt16(bytes[offset])
            case .utf16LittleEndian: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
            case .utf16BigEndian: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            }
            switch value {
            case 0x20: indent += 1
            case 0x09: indent = (indent / 8 + 1) * 8
            case 0x0A, 0x0D: return LineShape(isBlank: true, indent: indent)
            default: return LineShape(isBlank: false, indent: indent)
            }
            offset += step
        }
        return LineShape(isBlank: true, indent: indent)
    }
}
