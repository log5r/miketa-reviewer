/// 2 つのテキストの行を、共通の番号に置き換えたもの（設計書 8.2）。
///
/// 改行を含めたバイト列が一致する行は同じ番号になる。番号は 0 から `distinctCount - 1` まで。
/// 10 万行で数ミリ秒に収めるため、開番地法の表を自前で持ち、8 バイトずつ読んで比べる。
struct InternedLines {
    var old: [Int32]
    var new: [Int32]
    var distinctCount: Int

    init(old: DiffText, new: DiffText) {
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

        func intern(_ text: DiffText, _ buffer: UnsafeRawBufferPointer) -> [Int32] {
            [Int32](unsafeUninitializedCapacity: text.lineCount) { ids, initializedCount in
                text.lineEnds.withUnsafeBufferPointer { lineEnds in
                    var lineStart = 0
                    for line in 0..<lineEnds.count {
                        let lineEnd = lineEnds[line]
                        let bytes = UnsafeRawBufferPointer(rebasing: buffer[lineStart..<lineEnd])
                        lineStart = lineEnd
                        let hash = Self.hash(bytes)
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
                                if other.count == bytes.count, Self.equal(bytes, other) {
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
        old.bytes.withUnsafeBytes { oldBuffer in
            new.bytes.withUnsafeBytes { newBuffer in
                oldIDs = intern(old, oldBuffer)
                newIDs = intern(new, newBuffer)
            }
        }
        self.old = oldIDs
        self.new = newIDs
        distinctCount = distinct
    }

    /// 8 バイトずつ混ぜるハッシュ（暗号用ではない。表の中だけで使う）
    @inline(__always)
    static func hash(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
        let multiplier: UInt64 = 0x9E37_79B9_7F4A_7C15
        var hash = UInt64(bytes.count) &* multiplier
        var offset = 0
        while offset + 8 <= bytes.count {
            let word = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            hash = (hash ^ word) &* multiplier
            hash ^= hash >> 29
            offset += 8
        }
        var tail: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count {
            tail |= UInt64(bytes[offset]) << shift
            shift += 8
            offset += 1
        }
        hash = (hash ^ tail) &* multiplier
        return hash ^ (hash >> 32)
    }

    /// 同じ長さのバイト列が等しいか
    @inline(__always)
    static func equal(_ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset + 8 <= lhs.count {
            if lhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                != rhs.loadUnaligned(fromByteOffset: offset, as: UInt64.self) {
                return false
            }
            offset += 8
        }
        while offset < lhs.count {
            if lhs[offset] != rhs[offset] { return false }
            offset += 1
        }
        return true
    }
}
