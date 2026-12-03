import Foundation

/// 標準エラーを行に分ける（設計書 4.1 の進捗を受け取りながらの実行）。
///
/// `\n` と `\r` のどちらも区切りにする（git の進捗は同じ行を `\r` で書き換える）。区切りの文字は行に含めず、
/// 空の行は渡さない。区切りが来ないまま `maximumLineLength` を超えた行は、その長さごとに分けて渡す。
struct LineSplitter {
    /// 区切りのない行をためておく上限（バイト）
    static let maximumLineLength = 64 * 1024

    let maximumLineLength: Int
    private var pending: [UInt8] = []

    init(maximumLineLength: Int = Self.maximumLineLength) {
        precondition(maximumLineLength > 0, "The maximum line length must be positive")
        self.maximumLineLength = maximumLineLength
    }

    /// 読んだ分を足し、区切りまで来た行を `emit` に渡す
    mutating func append(_ chunk: UnsafeRawBufferPointer, emit: (Data) -> Void) {
        for byte in chunk {
            if byte == 0x0A || byte == 0x0D {
                flush(emit)
            } else {
                pending.append(byte)
                if pending.count >= maximumLineLength {
                    flush(emit)
                }
            }
        }
    }

    /// 出力の終わり。区切りのない最後の行を渡す
    mutating func finish(emit: (Data) -> Void) {
        flush(emit)
    }

    private mutating func flush(_ emit: (Data) -> Void) {
        guard !pending.isEmpty else { return }
        emit(Data(pending))
        pending.removeAll(keepingCapacity: true)
    }

    /// まとまった出力を行に分ける
    static func lines(in data: Data, maximumLineLength: Int = Self.maximumLineLength) -> [Data] {
        var splitter = LineSplitter(maximumLineLength: maximumLineLength)
        var lines: [Data] = []
        data.withUnsafeBytes { splitter.append($0) { lines.append($0) } }
        splitter.finish { lines.append($0) }
        return lines
    }
}
