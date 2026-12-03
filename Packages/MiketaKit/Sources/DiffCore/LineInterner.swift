/// 2 つのテキストの行を、共通の番号に置き換えたもの（設計書 8.2）。
///
/// 改行を含めたバイト列が一致する行は同じ番号になる。番号は 0 から `distinctCount - 1` まで。
/// 10 万行で数ミリ秒に収めるため、開番地法の表を自前で持ち、8 バイトずつ読んで比べる。
/// 長い行だけからなる内容でも止められるように、8 バイトを比較 1 回と数えて `DiffBudget` に記録する。
struct InternedLines {
    var old: [Int32]
    var new: [Int32]
    var distinctCount: Int

    init(old: DiffText, new: DiffText, budget: inout DiffBudget) throws {
        let total = old.lineCount + new.lineCount
        // 表の大きさは行の総数の 2 倍以上の 2 の冪
        var capacity = 16
        while capacity < 2 * total { capacity <<= 1 }
        let mask = capacity - 1

        // 枠ごとの番号（-1 は空き）とハッシュ値、番号ごとの代表の行のバイト列
        let slots = UnsafeMutableBufferPointer<Int32>.allocate(capacity: capacity)
        slots.initialize(repeating: -1)
        let slotHashes = UnsafeMutableBufferPointer<UInt64>.allocate(capacity: capacity)
        slotHashes.initialize(repeating: 0)
        let representatives = UnsafeMutableBufferPointer<UnsafeRawBufferPointer>.allocate(capacity: max(total, 1))
        defer {
            slots.deallocate()
            slotHashes.deallocate()
            representatives.deallocate()
        }
        var distinct = 0

        func intern(_ text: DiffText, _ buffer: UnsafeRawBufferPointer) throws -> [Int32] {
            try [Int32](unsafeUninitializedCapacity: text.lineCount) { ids, initializedCount in
                try text.lineEnds.withUnsafeBufferPointer { lineEnds in
                    var lineStart = 0
                    for line in 0..<lineEnds.count {
                        let lineEnd = lineEnds[line]
                        let bytes = UnsafeRawBufferPointer(rebasing: buffer[lineStart..<lineEnd])
                        lineStart = lineEnd
                        let hash = try Self.hash(bytes, budget: &budget)
                        var slot = Int(truncatingIfNeeded: hash) & mask
                        while true {
                            let id = slots[slot]
                            if id < 0 {
                                slots[slot] = Int32(distinct)
                                slotHashes[slot] = hash
                                representatives[distinct] = bytes
                                ids[line] = Int32(distinct)
                                distinct += 1
                                break
                            }
                            if slotHashes[slot] == hash {
                                let other = representatives[Int(id)]
                                if other.count == bytes.count, try Self.equal(bytes, other, budget: &budget) {
                                    ids[line] = id
                                    break
                                }
                            }
                            slot = (slot + 1) & mask
                        }
                    }
                }
                initializedCount = text.lineCount
            }
        }

        // 代表の行は元のバイト列を指すので、両方のバッファを開いたまま番号を振る
        var oldIDs: [Int32] = []
        var newIDs: [Int32] = []
        try old.bytes.withUnsafeBytes { oldBuffer in
            try new.bytes.withUnsafeBytes { newBuffer in
                oldIDs = try intern(old, oldBuffer)
                newIDs = try intern(new, newBuffer)
            }
        }
        self.old = oldIDs
        self.new = newIDs
        distinctCount = distinct
    }

    /// 1 回の記録までに読む語（8 バイト）の数
    private static let wordsPerSpend = DiffBudget.checkInterval

    /// 8 バイトずつ混ぜるハッシュ（暗号用ではない。表の中だけで使う）
    @inline(__always)
    static func hash(_ bytes: UnsafeRawBufferPointer, budget: inout DiffBudget) throws -> UInt64 {
        let multiplier: UInt64 = 0x9E37_79B9_7F4A_7C15
        var hash = UInt64(bytes.count) &* multiplier
        let wordEnd = bytes.count & ~7
        var offset = 0
        while offset < wordEnd {
            let chunkEnd = min(offset + 8 * wordsPerSpend, wordEnd)
            let chunkStart = offset
            while offset < chunkEnd {
                let word = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                hash = (hash ^ word) &* multiplier
                hash ^= hash >> 29
                offset += 8
            }
            try budget.spend((chunkEnd - chunkStart) / 8)
        }
        var tail: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            tail |= UInt64(bytes[offset]) << shift
            shift += 8
            offset += 1
        }
        try budget.spend()
        hash = (hash ^ tail) &* multiplier
        return hash ^ (hash >> 32)
    }

    /// 同じ長さのバイト列が等しいか
    @inline(__always)
    static func equal(
        _ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer, budget: inout DiffBudget
    ) throws -> Bool {
        let wordEnd = lhs.count & ~7
        var offset = 0
        while offset < wordEnd {
            let chunkEnd = min(offset + 8 * wordsPerSpend, wordEnd)
            let chunkStart = offset
            while offset < chunkEnd {
                if lhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                    != rhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self) {
                    return false
                }
                offset += 8
            }
            try budget.spend((chunkEnd - chunkStart) / 8)
        }
        while offset < lhs.count {
            if lhs[offset] != rhs[offset] { return false }
            offset += 1
        }
        return true
    }
}
